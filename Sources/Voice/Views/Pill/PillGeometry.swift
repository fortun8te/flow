import SwiftUI
import AppKit

// MARK: - Where the pill lives
//
// The pill docks at one of eight places. The panel is pinned to that place and the body is
// pinned inside the panel at the same point, so everything the pill becomes grows toward the
// open side of the screen: up from the bottom, down from the top, inward from a side or corner.

enum PillDockEdge: String, CaseIterable {
    case bottom, top, left, right, bottomLeft, bottomRight, topLeft, topRight

    /// The stored `voice.pillPosition` value.
    var anchor: String {
        switch self {
        case .bottom: return "bottomCenter"
        case .top: return "topCenter"
        default: return rawValue
        }
    }

    static func from(anchor: String) -> PillDockEdge {
        switch anchor {
        case "bottomCenter": return .bottom
        case "topCenter": return .top
        default: return PillDockEdge(rawValue: anchor) ?? .bottom
        }
    }

    /// The pinned point, as a fraction of the panel (and of the body).
    var pin: UnitPoint {
        switch self {
        case .bottom: return UnitPoint(x: 0.5, y: 1)
        case .top: return UnitPoint(x: 0.5, y: 0)
        case .left: return UnitPoint(x: 0, y: 0.5)
        case .right: return UnitPoint(x: 1, y: 0.5)
        case .bottomLeft: return UnitPoint(x: 0, y: 1)
        case .bottomRight: return UnitPoint(x: 1, y: 1)
        case .topLeft: return UnitPoint(x: 0, y: 0)
        case .topRight: return UnitPoint(x: 1, y: 0)
        }
    }

    var isSide: Bool { self == .left || self == .right }
    /// Horizontal direction toward the open screen: +1 right, -1 left, 0 both ways.
    var inward: CGFloat { pin.x == 0 ? 1 : pin.x == 1 ? -1 : 0 }
    /// Tips and lines sit on this side: -1 above, +1 below.
    var tipSide: CGFloat { pin.y == 0 ? 1 : -1 }

    /// The resting sliver lies along the edge it is docked on.
    func resting(_ size: CGSize) -> CGSize {
        isSide ? CGSize(width: size.height, height: size.width) : size
    }

    // MARK: Drop zones while moving the pill

    static let zoneLong: CGFloat = 112
    static let zoneShort: CGFloat = 70
    static let zoneInset: CGFloat = 10

    func zoneSize() -> CGSize {
        switch self {
        case .left, .right: return CGSize(width: Self.zoneShort, height: Self.zoneLong)
        case .bottom, .top: return CGSize(width: Self.zoneLong, height: Self.zoneShort)
        default: return CGSize(width: Self.zoneShort + 14, height: Self.zoneShort)
        }
    }

    /// Zone centre in a top-left space of `size` (the work area).
    func zoneCentre(in size: CGSize) -> CGPoint {
        let s = zoneSize()
        let x = pin.x * (size.width - 2 * Self.zoneInset - s.width) + Self.zoneInset + s.width / 2
        let y = pin.y * (size.height - 2 * Self.zoneInset - s.height) + Self.zoneInset + s.height / 2
        return CGPoint(x: x, y: y)
    }

    /// Where the dropped ghost lands: the pill's resting place.
    func anchor(in size: CGSize) -> CGPoint {
        CGPoint(x: pin.x * (size.width - 36) + 18, y: pin.y * (size.height - 36) + 18)
    }

    /// Nearest dock to a point by straight-line distance to the zone centres.
    static func nearest(to point: CGPoint, in size: CGSize) -> PillDockEdge {
        allCases.min { a, b in
            let pa = a.zoneCentre(in: size), pb = b.zoneCentre(in: size)
            return hypot(pa.x - point.x, pa.y - point.y) < hypot(pb.x - point.x, pb.y - point.y)
        } ?? .bottom
    }
}

// A top dock hangs from the menu bar: the panel's top edge is the menu bar's bottom edge, so nothing the pill draws
// ever covers the menu bar, and anything that slides past that edge goes out of sight as if behind the menu bar (into
// the camera notch on a MacBook). The resting sliver hangs from that edge as a small tab; working faces sit
// `PillTopDock.gap` below it.

enum PillTopDock {
    /// Space between the menu bar (or the notch) and a working pill.
    static let gap: CGFloat = 6
    /// How much of the resting tab tucks behind the menu bar edge, so it reads as hanging from it.
    static let restingTuck: CGFloat = 3
    /// The resting tab under a camera notch (what shows below the notch's edge).
    static let notchTab = CGSize(width: 44, height: 6)

    static func notchRadius(height: CGFloat) -> CGFloat { max(6, (height * 0.26).rounded()) }
    static let defaultNotchRadius: CGFloat = 10
    static let defaultNotchWidth: CGFloat = 185

    /// The camera notch of a screen, in screen coordinates, from the areas left and right of it.
    /// The areas may come in the screen's own space or in global space; the left one always starts at the
    /// screen's left edge, which tells them apart.
    static func notchRect(frame: CGRect, safeTop: CGFloat, left: CGRect?, right: CGRect?) -> CGRect? {
        guard safeTop > 0, let left, let right, right.minX - left.maxX > 20 else { return nil }
        let dx = abs(left.minX - frame.minX) < 0.5 ? 0 : frame.minX
        return CGRect(x: left.maxX + dx, y: frame.maxY - safeTop, width: right.minX - left.maxX, height: safeTop)
    }
}

/// Live placement facts the pill view reads: set by the panel, pinned by offscreen inspection.
@Observable
final class PillPlacement {
    /// The resting pill has tucked away (see `PillIdleTuck`).
    var tucked = false
    /// The frontmost window on the pill's display is in macOS full screen.
    var fullscreenSuppressed = false
    /// The pill sits right under a camera notch (top dock on a notched screen).
    var underNotch = false
    /// The notch's bottom corner radius, which the pill's corners match under it (PURE's island uses the same).
    var notchRadius: CGFloat = PillTopDock.defaultNotchRadius
    /// The notch's width, which a working pill under it matches.
    var notchWidth: CGFloat = PillTopDock.defaultNotchWidth
    /// The place the panel is at now. The panel sets it in the same step as its own frame, so the pill never
    /// draws one place's layout at another. Nil (previews): the stored place.
    var dock: PillDockEdge?
}

/// Hiding the idle pill. After `delay` at rest (no hover, notice, meeting, error, drag or hidden hour) the
/// pill fades completely away. Top docks also slide toward the menu bar; other docks shrink as they fade.
/// Hovering its place (or the menu bar or notch above a top dock), the hotkey, or any notice brings it back.
enum PillIdleTuck {
    static let enabledKey = "voice.pillIdleHide"
    static let delayKey = "voice.pillIdleHideSeconds"
    static let defaultDelay: TimeInterval = 4

    static func enabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? true
    }

    /// Seconds at rest before tucking: 4 by default, kept between 1.5 and 60.
    static func delay(_ defaults: UserDefaults = .standard) -> TimeInterval {
        guard let raw = defaults.object(forKey: delayKey) as? Double, raw.isFinite else { return defaultDelay }
        return min(60, max(1.5, raw))
    }

    static func eligible(idle: Bool, hovered: Bool, notice: Bool, meeting: Bool, error: Bool, hidden: Bool,
                         dragging: Bool) -> Bool {
        idle && !hovered && !notice && !meeting && !error && !hidden && !dragging
    }

    /// The small shape other docks shrink to while fading out.
    static let sliver = CGSize(width: 24, height: 4)
    /// Final position for a top dock without a notch; the pill is transparent there.
    static let lip: CGFloat = 2

    /// Only a top-centre pill under a camera notch slides fully out of sight.
    static func hidesFully(dock: PillDockEdge, underNotch: Bool) -> Bool { dock == .top && underNotch }

    /// Where the pointer wakes a tucked pill, in screen coordinates (y up): the resting sliver's place with a
    /// halo, and for a top dock the strip of menu bar above it, plus the notch when it hangs under one.
    static func wakeZone(dock: PillDockEdge, panel: CGRect, screen: CGRect, notch: CGRect?,
                         resting: CGSize = PillSkin.standard.metrics.resting) -> CGRect {
        let local = PillLayoutEngine.bodyRect(dock.resting(resting), dock: dock, in: panel.size)
        var zone = CGRect(x: panel.minX + local.minX, y: panel.maxY - local.maxY, width: local.width, height: local.height)
            .insetBy(dx: -22, dy: -14)
        guard dock.pin.y == 0 else { return zone }
        zone = zone.union(CGRect(x: zone.minX, y: zone.maxY, width: zone.width, height: max(0, screen.maxY - zone.maxY)))
        if let notch, dock == .top, notch.minX <= zone.midX, zone.midX <= notch.maxX { zone = zone.union(notch) }
        return zone
    }
}

// MARK: - The body's pieces

/// The body and the pieces that bud off it. Each is one rounded rectangle of the metaball field.
enum PillSlot: Int, CaseIterable {
    case body, tip, lead, trail
}

struct PillSlotFrame: Equatable {
    var rect: CGRect
    var radius: CGFloat
    /// 0 while merged into the body, 1 when fully out.
    var presence: CGFloat
}

/// A drawer under a camera notch: how wide the notch is and how far the panel reaches up into it, so the
/// notch's rounded bottom corners are filled and the two read as one black shape.
struct PillDrawer: Equatable {
    var width: CGFloat
    var reach: CGFloat
}

/// Everything about the shape at one moment as one vector, so all of it moves on the same spring.
///
/// Lanes 0-23 are the four slots (x, y, width, height, radius, presence). The rest are named in `Lane`.
struct PillGeometry: VectorArithmetic, Equatable {
    static let lanes = 6
    private enum Lane {
        static let centreX = 24, centresX = 25, centreY = 26, centresY = 27
        static let hiddenTop = 30, blend = 31
        /// The sign's and the wave's middle, measured from the body's top left corner.
        static let signX = 32, signY = 33, waveX = 34, waveY = 35
        /// 1 while the body is a capsule: its ends stay true half circles at every size on the way.
        static let capsule = 36
        /// 1 at rest: the resting fill, edge and missing shadow blend in with the shape.
        static let rest = 37
        static let drawerWidth = 38, drawerReach = 39
    }
    var values: SIMD64<Double>

    init(values: SIMD64<Double> = .zero) { self.values = values }

    /// `centre`: the x the whole visible cluster (body plus side buttons) stays centred on. Nil for side and
    /// corner docks, whose outer edge is pinned instead. `centreY` does the same for a side dock's column.
    init(slots: [PillSlotFrame], blend: CGFloat, hiddenTop: CGFloat = 0, centre: CGFloat? = nil, centreY: CGFloat? = nil,
         sign: CGPoint = .zero, wave: CGPoint = .zero, capsule: Bool = false, rest: Bool = false, drawer: PillDrawer? = nil) {
        var v = SIMD64<Double>.zero
        for (i, s) in slots.prefix(PillSlot.allCases.count).enumerated() {
            let o = i * Self.lanes
            v[o] = s.rect.minX; v[o + 1] = s.rect.minY; v[o + 2] = s.rect.width; v[o + 3] = s.rect.height
            v[o + 4] = s.radius; v[o + 5] = s.presence
        }
        if let centre { v[Lane.centreX] = centre; v[Lane.centresX] = 1 }
        if let centreY { v[Lane.centreY] = centreY; v[Lane.centresY] = 1 }
        v[Lane.hiddenTop] = hiddenTop
        v[Lane.blend] = blend
        v[Lane.signX] = sign.x; v[Lane.signY] = sign.y; v[Lane.waveX] = wave.x; v[Lane.waveY] = wave.y
        v[Lane.capsule] = capsule ? 1 : 0
        v[Lane.rest] = rest ? 1 : 0
        if let drawer { v[Lane.drawerWidth] = drawer.width; v[Lane.drawerReach] = drawer.reach }
        values = v
    }

    /// How far the body's shape reaches up past its visible top (under a notch, so its top is flat and flush).
    /// Content and hit testing use the visible rect; only the shader draws the taller shape.
    var hiddenTop: CGFloat { max(0, values[Lane.hiddenTop]) }
    /// 0 while working, 1 at rest.
    var rest: Double { min(1, max(0, values[Lane.rest])) }
    var blend: CGFloat { max(0, values[Lane.blend]) }
    var drawer: PillDrawer? {
        values[Lane.drawerWidth] > 0.5 ? PillDrawer(width: values[Lane.drawerWidth], reach: values[Lane.drawerReach]) : nil
    }

    /// Where the sign and the wave are centred, in panel points.
    var sign: CGPoint { inBody(values[Lane.signX], values[Lane.signY]) }
    var wave: CGPoint { inBody(values[Lane.waveX], values[Lane.waveY]) }
    private func inBody(_ x: Double, _ y: Double) -> CGPoint {
        let body = slot(.body).rect
        return CGPoint(x: body.minX + x, y: body.minY + y)
    }

    /// Every piece where it is drawn. The shift follows what is drawn, so it holds at every moment of a spring.
    func slot(_ slot: PillSlot) -> PillSlotFrame {
        var frame = rawSlot(slot)
        if slot != .tip {
            let shift = centring
            frame.rect.origin.x += shift.width
            frame.rect.origin.y += shift.height
        }
        return frame
    }

    private var centring: CGSize {
        guard values[Lane.centresX] > 0 || values[Lane.centresY] > 0 else { return .zero }
        let buds = drawnBuds()
        let area = [buds.lead.frame, buds.trail.frame].reduce(rawSlot(.body).rect) { $1.rect.width > 0 ? $0.union($1.rect) : $0 }
        return CGSize(width: values[Lane.centresX] > 0 ? (values[Lane.centreX] - area.midX) * min(1, values[Lane.centresX]) : 0,
                      height: values[Lane.centresY] > 0 ? (values[Lane.centreY] - area.midY) * min(1, values[Lane.centresY]) : 0)
    }

    private func rawSlot(_ slot: PillSlot) -> PillSlotFrame {
        let o = slot.rawValue * Self.lanes
        let size = CGSize(width: max(0, values[o + 2]), height: max(0, values[o + 3]))
        // Between two capsules the ends stay half circles of the size of this moment, also while a standing
        // capsule becomes a lying one. The plain radius lane would be a square block halfway.
        let round = slot == .body && values[Lane.capsule] > 0.999
        return PillSlotFrame(rect: CGRect(origin: CGPoint(x: values[o], y: values[o + 1]), size: size),
                             radius: round ? min(size.width, size.height) / 2 : max(0, values[o + 4]),
                             presence: min(1, max(0, values[o + 5])))
    }

    /// The floats the shader reads: 6 per slot. The body is taller by `hiddenTop`, upward. A side button's last
    /// float says how much it may melt: 1 on its own, 0 once it is part of the pill, so a pill that takes its
    /// buttons in is simply a longer pill with straight sides. The tip is a plate of its own (`tipValues`).
    var shaderValues: [Float] {
        var floats = [Float](repeating: 0, count: PillSlot.allCases.count * Self.lanes)
        func put(_ frame: PillSlotFrame, _ slot: PillSlot, shift: CGSize, last: CGFloat) {
            let o = slot.rawValue * Self.lanes
            floats[o] = Float(frame.rect.minX + shift.width); floats[o + 1] = Float(frame.rect.minY + shift.height)
            floats[o + 2] = Float(frame.rect.width); floats[o + 3] = Float(frame.rect.height)
            floats[o + 4] = Float(frame.radius); floats[o + 5] = Float(last)
        }
        let shift = centring, buds = drawnBuds()
        var whole = rawSlot(.body)
        whole.rect = Self.whole(whole, buds).rect
        put(whole, .body, shift: shift, last: 1)
        for (slot, bud) in [(PillSlot.lead, buds.lead), (.trail, buds.trail)] where bud.loose > Self.taken {
            put(bud.frame, slot, shift: shift, last: bud.frame.presence <= 0.002 ? 0 : 0.01 + 0.99 * bud.loose)
        }
        // Under a notch the shader draws the part above the visible top itself (`dockValues`).
        let extra = drawer == nil ? Float(hiddenTop) : 0
        if extra > 0 { floats[1] -= extra; floats[3] += extra }
        return floats
    }

    /// The body together with the buttons it has fully taken in, in panel points: one longer pill. The progress light
    /// runs through all of it. `loose` is how far the loosest visible button still is from that.
    var pill: (rect: CGRect, loose: CGFloat) {
        let shift = centring, whole = Self.whole(rawSlot(.body), drawnBuds())
        return (whole.rect.offsetBy(dx: shift.width, dy: shift.height), whole.loose)
    }

    /// Below this a button is part of the body: same height, same round end, no waist.
    private static let taken: CGFloat = 0.01

    private static func whole(_ body: PillSlotFrame, _ buds: (lead: (frame: PillSlotFrame, loose: CGFloat), trail: (frame: PillSlotFrame, loose: CGFloat)))
        -> (rect: CGRect, loose: CGFloat) {
        var rect = body.rect, loose: CGFloat = 0
        for bud in [buds.lead, buds.trail] where bud.frame.rect.width > 0 {
            if bud.loose <= taken { rect = rect.union(bud.frame.rect) } else if bud.frame.presence > 0.002 { loose = max(loose, bud.loose) }
        }
        return (rect, loose)
    }

    /// The tip as the only piece of its own plate.
    var tipValues: [Float] {
        let tip = rawSlot(.tip)
        return [Float(tip.rect.minX), Float(tip.rect.minY), Float(tip.rect.width), Float(tip.rect.height), Float(tip.radius), 1]
    }

    /// For the shader, under a notch: where the notch ends, its middle, how much of its width the pill takes up, on.
    var dockValues: (Float, Float, Float, Float) {
        guard let drawer else { return (0, 0, 0, 0) }
        let body = slot(.body).rect
        return (Float(drawer.reach), Float(body.midX), Float(min(body.width, drawer.width)), 1)
    }

    /// The side buttons as drawn, each with how loose it is (1 on its own, 0 fully taken in). Two on the same side
    /// form a chain: the far one goes into the near one, the near one into the body.
    private func drawnBuds() -> (lead: (frame: PillSlotFrame, loose: CGFloat), trail: (frame: PillSlotFrame, loose: CGFloat)) {
        let body = rawSlot(.body), lead = rawSlot(.lead), trail = rawSlot(.trail)
        let a = lead.rect.midX - body.rect.midX, b = trail.rect.midX - body.rect.midX
        guard values[Lane.centresX] <= 0, values[Lane.centresY] <= 0, a * b > 0 else {
            return (Self.merge(lead, into: body), Self.merge(trail, into: body))
        }
        if abs(a) <= abs(b) {
            let near = Self.merge(lead, into: body)
            return (near, Self.merge(trail, into: near.frame))
        }
        let near = Self.merge(trail, into: body)
        return (Self.merge(lead, into: near.frame), near)
    }

    /// How a side button is drawn where it touches the body. It takes the body's own height and roundness as it goes
    /// in and runs on underneath it, so the pill only gets shorter or longer. Beside a tall card it slips inside.
    func merged(_ bud: PillSlotFrame) -> PillSlotFrame { Self.merge(bud, into: slot(.body)).frame }

    private static func merge(_ bud: PillSlotFrame, into body: PillSlotFrame) -> (frame: PillSlotFrame, loose: CGFloat) {
        guard bud.rect.width > 0, bud.rect.height > 0, body.rect.width > 0 else { return (bud, 1) }
        // Above or below the body: the same thing with the axes swapped.
        if abs(bud.rect.midY - body.rect.midY) > abs(bud.rect.midX - body.rect.midX) + 0.01 {
            let turned = merge(bud.turned, into: body.turned)
            return (turned.frame.turned, turned.loose)
        }
        let left = bud.rect.midX < body.rect.midX
        let apart = left ? body.rect.minX - bud.rect.maxX : bud.rect.minX - body.rect.maxX
        let depth = min(1, max(0, (3 - apart) / 8))
        guard depth > 0 else { return (bud, 1) }
        let t = depth * depth * (3 - 2 * depth)
        var out = bud
        if body.rect.height > bud.rect.height * 1.9 {
            let past = left ? max(0, body.rect.minX - bud.rect.minX) : max(0, bud.rect.maxX - body.rect.maxX)
            out.rect.origin.x += (left ? past : -past) * t
            return (out, 1 - t)
        }
        let height = bud.rect.height + (body.rect.height - bud.rect.height) * t
        // The outer edge stays where the spring put it. The rest runs on inward under the body, by a full
        // thickness once it is in, so no waist is left between two round ends.
        let under = min(body.rect.height, body.rect.width / 2) * t
        let width = max(bud.rect.width, height) + under
        out.rect = CGRect(x: left ? bud.rect.minX : bud.rect.maxX - width,
                          y: bud.rect.midY + (body.rect.midY - bud.rect.midY) * t - height / 2, width: width, height: height)
        out.radius = min(height / 2, bud.radius + (max(body.radius, height / 2) - bud.radius) * t)
        return (out, 1 - t)
    }

    static var zero: PillGeometry { PillGeometry() }
    static func + (a: PillGeometry, b: PillGeometry) -> PillGeometry { PillGeometry(values: a.values + b.values) }
    static func - (a: PillGeometry, b: PillGeometry) -> PillGeometry { PillGeometry(values: a.values - b.values) }
    mutating func scale(by rhs: Double) { values *= rhs }
    var magnitudeSquared: Double { (values * values).sum() }

    /// The sign stays at the same distance from the leading end as in `other`.
    mutating func keepSign(of other: PillGeometry) { values[Lane.signX] = other.values[Lane.signX] }

    /// The sign put at `other`'s distance from the leading end at once. `standing`: this pill stood along a side
    /// edge, so its height across says nothing either.
    mutating func placeSign(as other: PillGeometry, standing: Bool) {
        values[Lane.signX] = other.values[Lane.signX]
        if standing { values[Lane.signY] = other.values[Lane.signY] }
    }
    mutating func stopSign() { values[Lane.signX] = 0; values[Lane.signY] = 0 }

    /// The tip's place and size taken from `other`, with its own presence: a tip appears where it belongs and
    /// leaves from where it is, it never flies there.
    func tipFrame(from other: PillGeometry, dy: CGFloat = 0, dx: CGFloat = 0) -> PillGeometry {
        var copy = self
        let o = PillSlot.tip.rawValue * Self.lanes
        for lane in o..<(o + 5) { copy.values[lane] = other.values[lane] }
        copy.values[o] += dx
        copy.values[o + 1] += dy
        return copy
    }
}

extension PillSlotFrame {
    fileprivate var turned: PillSlotFrame {
        PillSlotFrame(rect: CGRect(x: rect.minY, y: rect.minX, width: rect.height, height: rect.width), radius: radius, presence: presence)
    }
}

// MARK: - Layout

enum PillLayoutEngine {
    /// Space between the body and the panel edge on its pinned side (room for the shadow).
    static let inset: CGFloat = 8

    /// The body's frame in a panel of `bounds`.
    static func bodyRect(_ size: CGSize, dock: PillDockEdge, in bounds: CGSize) -> CGRect {
        let pin = dock.pin
        let px = pin.x * (bounds.width - 2 * inset) + inset
        let py = pin.y * (bounds.height - 2 * inset) + inset
        return CGRect(x: px - size.width * pin.x, y: py - size.height * pin.y, width: size.width, height: size.height)
    }

    /// Every slot for a look, laid out from the body. Inactive pieces sit merged just inside the
    /// body edge they will bud from, so appearing and leaving both pass through a neck.
    static func geometry(_ look: PillLook, dock: PillDockEdge, in bounds: CGSize, skin: PillSkin,
                         lift: CGFloat = 1) -> PillGeometry {
        let m = skin.metrics
        var body = bodyRect(look.size, dock: dock, in: bounds)
        if let edge = look.edgeInset { body = Self.placed(body, edgeInset: edge, dock: dock, in: bounds) }
        if lift != 1 { body = scaled(body, by: lift, pin: dock.pin) }
        let gap = m.budGap
        var slots = [PillSlotFrame](repeating: PillSlotFrame(rect: .zero, radius: 0, presence: 0), count: PillSlot.allCases.count)
        slots[PillSlot.body.rawValue] = PillSlotFrame(rect: body, radius: look.radius, presence: 1)

        // The buttons beside the body: both ways from a centred dock, one above and one below at a side, both
        // inward from a corner, and inside the two ends of a drawer under the notch.
        let plain = CGSize(width: m.thickness, height: m.thickness)
        func turned(_ size: CGSize) -> CGSize { look.vertical ? CGSize(width: size.height, height: size.width) : size }
        let leadSize = turned(look.lead?.size(m) ?? plain), trailSize = turned(look.trail?.size(m) ?? plain)
        let leadRect: CGRect, trailRect: CGRect
        if look.drawer != nil {
            leadRect = CGRect(x: body.minX, y: body.midY - leadSize.height / 2, width: leadSize.width, height: leadSize.height).offsetBy(dx: 2, dy: 0)
            trailRect = CGRect(x: body.maxX - trailSize.width, y: body.midY - trailSize.height / 2,
                               width: trailSize.width, height: trailSize.height).offsetBy(dx: -2, dy: 0)
        } else if dock.isSide {
            leadRect = CGRect(x: body.midX - leadSize.width / 2, y: body.minY - gap - leadSize.height, width: leadSize.width, height: leadSize.height)
            trailRect = CGRect(x: body.midX - trailSize.width / 2, y: body.maxY + gap, width: trailSize.width, height: trailSize.height)
        } else {
            func beside(_ size: CGSize, along offset: CGFloat, leading: Bool) -> CGRect {
                CGRect(x: leading ? body.minX - gap - offset - size.width : body.maxX + gap + offset,
                       y: body.midY - size.height / 2, width: size.width, height: size.height)
            }
            if dock.inward > 0 {
                leadRect = beside(leadSize, along: 0, leading: false)
                trailRect = beside(trailSize, along: look.lead == nil ? 0 : leadSize.width + gap, leading: false)
            } else if dock.inward < 0 {
                trailRect = beside(trailSize, along: 0, leading: true)
                leadRect = beside(leadSize, along: look.trail == nil ? 0 : trailSize.width + gap, leading: true)
            } else {
                leadRect = beside(leadSize, along: 0, leading: true)
                trailRect = beside(trailSize, along: 0, leading: false)
            }
        }
        let corner: CGFloat
        switch skin.surface.corners {
        case .capsule: corner = .greatestFiniteMagnitude
        case .rounded(let r): corner = r
        }
        slots[PillSlot.lead.rawValue] = budFrame(active: look.lead != nil, out: leadRect, body: body, corner: corner)
        slots[PillSlot.trail.rawValue] = budFrame(active: look.trail != nil, out: trailRect, body: body, corner: corner)

        // The tip: a small plate toward the open screen, above, below or beside the pill.
        let tipSize = look.tip.map { CGSize(width: skin.type.width($0.label + ($0.key.isEmpty ? "" : " " + $0.key), .tooltip)
                                                + ($0.mic == nil ? 0 : PillToken.micSignSize.points + PillTipText.micGap)
                                                + m.tooltipPadding * 2, height: m.tooltipHeight) }
            ?? CGSize(width: m.tooltipHeight * 2, height: m.tooltipHeight)
        let tipOrigin: CGPoint
        if dock.isSide {
            tipOrigin = CGPoint(x: dock.inward > 0 ? body.maxX + gap : body.minX - gap - tipSize.width, y: body.midY - tipSize.height / 2)
        } else {
            let x = dock.inward == 0 ? body.midX - tipSize.width / 2 : dock.inward > 0 ? body.minX : body.maxX - tipSize.width
            tipOrigin = CGPoint(x: x, y: dock.tipSide < 0 ? body.minY - gap - tipSize.height : body.maxY + gap)
        }
        slots[PillSlot.tip.rawValue] = PillSlotFrame(rect: CGRect(origin: tipOrigin, size: tipSize),
                                                     radius: min(corner, tipSize.height / 2), presence: look.tip == nil ? 0 : 1)
        func along(_ value: CGFloat) -> CGPoint {
            look.vertical ? CGPoint(x: body.width / 2, y: value) : CGPoint(x: value, y: body.height / 2)
        }
        let capsule = skin.surface.corners == .capsule && !look.face.isCard && look.drawer == nil
        return PillGeometry(slots: slots, blend: look.blend ?? m.blend, hiddenTop: look.hiddenTop,
                            centre: dock.inward == 0 ? dockCentre(dock, in: bounds) : nil,
                            centreY: dock.isSide ? bounds.height / 2 : nil,
                            sign: along(look.signAt), wave: along(look.waveAt),
                            capsule: capsule, rest: look.face.isResting, drawer: look.drawer)
    }

    /// The x a centred dock is pinned to.
    private static func dockCentre(_ dock: PillDockEdge, in bounds: CGSize) -> CGFloat {
        dock.pin.x * (bounds.width - 2 * inset) + inset
    }

    /// Which way a tip slides as it fades: toward the pill.
    static func tipTravel(_ dock: PillDockEdge) -> CGSize {
        dock.isSide ? CGSize(width: -5 * dock.inward, height: 0) : CGSize(width: 0, height: -5 * dock.tipSide)
    }

    /// A bud fully out, or merged just inside the body edge it buds from.
    private static func budFrame(active: Bool, out: CGRect, body: CGRect, corner: CGFloat) -> PillSlotFrame {
        let radius = min(corner, min(out.width, out.height) / 2)
        if active { return PillSlotFrame(rect: out, radius: radius, presence: 1) }
        let seed = min(body.height, body.width, out.height, out.width) * 0.5
        let cx = min(max(out.midX, body.minX + seed / 2), body.maxX - seed / 2)
        let cy = min(max(out.midY, body.minY + seed / 2), body.maxY - seed / 2)
        return PillSlotFrame(rect: CGRect(x: cx - seed / 2, y: cy - seed / 2, width: seed, height: seed),
                             radius: seed / 2, presence: 0)
    }

    /// The body moved to `edgeInset` from the panel edge it is pinned to: the top or bottom edge for
    /// centred and corner docks, the side for side docks. A negative inset reaches past the edge, where
    /// the window clips it (a top dock tucking behind the menu bar).
    static func placed(_ rect: CGRect, edgeInset: CGFloat, dock: PillDockEdge, in bounds: CGSize) -> CGRect {
        var r = rect
        if dock.isSide {
            r.origin.x = dock.pin.x == 0 ? edgeInset : bounds.width - edgeInset - r.width
        } else {
            r.origin.y = dock.pin.y == 0 ? edgeInset : bounds.height - edgeInset - r.height
        }
        return r
    }

    private static func scaled(_ rect: CGRect, by factor: CGFloat, pin: UnitPoint) -> CGRect {
        let w = rect.width * factor, h = rect.height * factor
        let px = rect.minX + rect.width * pin.x, py = rect.minY + rect.height * pin.y
        return CGRect(x: px - w * pin.x, y: py - h * pin.y, width: w, height: h)
    }

    /// Union of the clickable pieces, for the panel's hit testing.
    static func hitArea(_ geometry: PillGeometry) -> CGRect {
        PillSlot.allCases.reduce(CGRect.null) { area, slot in
            let frame = geometry.slot(slot)
            return frame.presence > 0.5 && slot != .tip ? area.union(frame.rect) : area
        }
    }
}
