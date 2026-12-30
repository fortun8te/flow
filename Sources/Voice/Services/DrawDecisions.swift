import AppKit
import ImageIO
import UniformTypeIdentifiers

struct DrawView: Equatable, Sendable {
    static let columns = 96, rows = 64
    let crop: CGRect
    let cells: [UInt8]

    init(crop: CGRect, cells: [UInt8]) { self.crop = crop; self.cells = cells }

    init?(screen: CGImage, crop: CGRect, scale: CGFloat) {
        let part = CGRect(x: crop.minX * scale, y: crop.minY * scale, width: crop.width * scale, height: crop.height * scale)
        var cells = [UInt8](repeating: 0, count: Self.columns * Self.rows)
        guard let cut = screen.cropping(to: part) else { return nil }
        let drawn = cells.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: Self.columns, height: Self.rows, bitsPerComponent: 8,
                                          bytesPerRow: Self.columns, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(cut, in: CGRect(x: 0, y: 0, width: Self.columns, height: Self.rows))
            return true
        }
        guard drawn else { return nil }
        self.init(crop: crop, cells: cells)
    }

    /// Scrolled, another page, another app: anything more than a blinking cursor or a running clock.
    func changed(from other: DrawView) -> Bool {
        guard cells.count == other.cells.count, !cells.isEmpty else { return true }
        func middle(_ values: [UInt8]) -> Int { Int(values.sorted()[values.count / 2]) }
        let here = middle(cells), there = middle(other.cells)
        var moved = 0, busy = 0
        for (a, b) in zip(cells, other.cells) {
            if abs(Int(a) - Int(b)) > 14 { moved += 1 }
            if abs(Int(a) - here) > 14 || abs(Int(b) - there) > 14 { busy += 1 }
        }
        return moved >= max(40, busy / 5)
    }
}

/// Does a new line belong to the last picture?
enum DrawJoin {
    /// How long after one line another at the same place still belongs to it.
    static let time: TimeInterval = 1.8

    struct Last {
        let display: CGDirectDisplayID
        let strokes: [[CGPoint]]
        let ended: TimeInterval
        let screen: CGSize
        var crop: CGRect { DrawFrame.crop(strokes.flatMap { $0 }, screen: screen) }
    }

    /// Asked when the pen goes down.
    static func mayAdd(to last: Last, display: CGDirectDisplayID, start: CGPoint, now: TimeInterval) -> Bool {
        last.display == display && now - last.ended <= time && last.crop.insetBy(dx: -24, dy: -24).contains(start)
    }

    enum Verdict: String { case adds, viewChanged = "view_changed", notChecked = "not_checked", secondCircle = "second_circle", elsewhere }

    /// Asked when the pen goes up. `viewChanged` is nil when there was no time to look.
    static func verdict(_ made: [[CGPoint]], to last: Last, viewChanged: Bool?) -> Verdict {
        guard let viewChanged else { return .notChecked }
        if viewChanged { return .viewChanged }
        if made.contains(where: isLoop), last.strokes.contains(where: isLoop) { return .secondCircle }
        let all = DrawFrame.crop((last.strokes + made).flatMap { $0 }, screen: last.screen)
        return all.width * all.height > last.crop.width * last.crop.height * 1.7 ? .elsewhere : .adds
    }

    /// A circle around something, however sloppy: it comes back near its start, or crosses itself around most of its length.
    static func isLoop(_ points: [CGPoint]) -> Bool {
        guard points.count > 8, let first = points.first, let last = points.last else { return false }
        let box = DrawFrame.bounds(points)
        guard min(box.width, box.height) >= 14 else { return false }
        if DrawFrame.tidy(points).count < points.count { return true }
        return hypot(first.x - last.x, first.y - last.y) < 0.35 * max(box.width, box.height)
    }
}

/// Two displays: which one the line belongs to.
enum DrawCrossing {
    static func restarts(_ strokes: [[CGPoint]], pressing: Bool) -> Bool {
        !pressing && !strokes.contains(where: DrawJoin.isLoop)
    }
}

/// The copy that is pasted. The full PNG stays in the history. A chat keeps a draft's pictures in a small store
/// (T3: about 5 million characters for everything), and 35 PNGs of 1 to 2.6 MB each got a warning on every one.
enum DrawLight {
    static let total = 2_700_000
    static let most = 700_000
    static let steps: [(side: CGFloat, quality: CGFloat)] = [(2000, 0.82), (1600, 0.72), (1400, 0.64), (1200, 0.6), (1000, 0.58)]

    static func budget(_ count: Int) -> Int { min(most, total / max(1, count)) }

    /// The largest step that fits. The last one is always taken: smaller than that and text stops being readable.
    static func encode(_ image: CGImage, budget: Int) -> Data? {
        var out: Data?
        for step in steps {
            let data = NSMutableData()
            guard let to = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return out }
            CGImageDestinationAddImage(to, image, [kCGImageDestinationLossyCompressionQuality: step.quality,
                                                   kCGImageDestinationImageMaxPixelSize: min(step.side, CGFloat(max(image.width, image.height)))] as CFDictionary)
            guard CGImageDestinationFinalize(to) else { return out }
            out = data as Data
            if data.length <= budget { break }
        }
        return out
    }
}
