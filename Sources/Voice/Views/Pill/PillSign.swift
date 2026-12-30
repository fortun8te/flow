import SwiftUI
import CoreAudio

// MARK: - The sign at the leading end
//
// It keeps its place while one becomes the other, so the pill never rearranges itself around it.

enum PillSign: Equatable {
    case mic(PillMicKind)
    case spinner
    case tone(PillTone)

    var key: String {
        switch self {
        case .mic(let kind): return "mic-" + kind.rawValue
        case .spinner: return "spinner"
        case .tone(let tone): return "tone-\(tone)"
        }
    }
}

/// What kind of microphone is recording.
enum PillMicKind: String, CaseIterable, Equatable, Sendable {
    /// The Mac's own.
    case laptop
    /// A microphone on a cable (USB, Thunderbolt, a display's or a camera's).
    case desk
    /// AirPods and other Bluetooth headsets.
    case earbuds
    /// An iPhone over Continuity.
    case phone
    /// Software that hands sound on, such as Clean Mic.
    case virtual

    /// From the device that was verified to record. The transport decides; the name only separates an iPhone,
    /// which macOS reports as a Continuity camera, and drivers that give no transport.
    static func of(transport: UInt32?, name: String) -> PillMicKind {
        let lower = name.lowercased()
        switch transport ?? kAudioDeviceTransportTypeUnknown {
        case kAudioDeviceTransportTypeBuiltIn: return .laptop
        case kAudioDeviceTransportTypeContinuityCaptureWired, kAudioDeviceTransportTypeContinuityCaptureWireless: return .phone
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return .earbuds
        case kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate: return .virtual
        case kAudioDeviceTransportTypeUnknown:
            if lower.contains("iphone") || lower.contains("ipad") { return .phone }
            if lower.contains("airpods") || lower.contains("buds") { return .earbuds }
            if lower.contains("macbook") || lower.contains("built-in") { return .laptop }
            return .desk
        default:
            return lower.contains("iphone") ? .phone : .desk
        }
    }

    static func shortName(_ name: String, kind: PillMicKind) -> String {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = clean.lowercased()
        if lower.contains("airpods") {
            return lower.contains("max") ? "AirPods Max" : lower.contains("pro") ? "AirPods Pro" : "AirPods"
        }
        switch kind {
        case .laptop: return lower.contains("macbook") ? "MacBook" : "Mac"
        case .phone: return lower.contains("ipad") ? "iPad" : "iPhone"
        default: break
        }
        var words: [String] = clean.split(whereSeparator: { $0 == " " || $0 == "-" || $0 == "_" || $0 == "(" || $0 == ")" }).map(String.init)
        if let first = words.first?.lowercased(), words.count > 1, first.hasSuffix("'s") || first.hasSuffix("’s") { words.removeFirst() }
        let filler: Set<String> = ["microphone", "mic", "usb", "audio", "device", "input", "analog", "analogue", "stereo", "mono", "digital"]
        let kept = words.filter { !filler.contains($0.lowercased()) }
        if !kept.isEmpty, kind != .virtual { words = kept }
        // A model number says it all.
        if let model = words.first(where: { $0.count >= 3 && $0.contains(where: \.isNumber) && $0.contains(where: \.isLetter) }) {
            let bare = model.uppercased().hasSuffix("USB") && model.count > 5 ? String(model.dropLast(3)) : model
            return String(bare.prefix(14))
        }
        var out = ""
        for word in words {
            let next = out.isEmpty ? word : out + " " + word
            if next.count > 16 { break }
            out = next
        }
        return out.isEmpty ? String(clean.prefix(16)) : out
    }
}

/// Which microphone is recording, as the pill shows it. Fed only with a device that was verified to be running
/// (`AudioCaptureService`); until then there is nothing to show.
@MainActor @Observable
final class PillMic {
    static let shared = PillMic()

    struct Shown: Equatable { var uid: String; var kind: PillMicKind; var name: String }

    /// The microphone of the dictation in progress. Nil at rest and until it is known.
    private(set) var current: Shown?
    /// Its name, for the moment it is news.
    private(set) var news: String?

    static let newsSeconds = 1.2
    static let lastKey = "flow.pillLastMicUID"
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var newsTask: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// The very first one is not.
    static func isNews(uid: String, last: String?) -> Bool { last.map { $0 != uid } ?? false }

    /// Called while a dictation records, as often as wanted: only a change does anything.
    func hears(uid: String, name: String, transport: UInt32?) {
        guard current?.uid != uid, !uid.isEmpty, !name.isEmpty else { return }
        let kind = PillMicKind.of(transport: transport, name: name)
        let shown = Shown(uid: uid, kind: kind, name: PillMicKind.shortName(name, kind: kind))
        let last = current?.uid ?? defaults.string(forKey: Self.lastKey)
        current = shown
        defaults.set(uid, forKey: Self.lastKey)
        guard Self.isNews(uid: uid, last: last) else { return }
        news = shown.name
        newsTask?.cancel()
        newsTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.newsSeconds))
            if !Task.isCancelled { self?.news = nil }
        }
    }

    /// The dictation ended.
    func rest() {
        guard current != nil || news != nil else { return }
        newsTask?.cancel()
        current = nil
        news = nil
    }
}

/// Follows the microphone of a dictation while it runs.
@MainActor
enum PillMicWatch {
    /// The capture service's own word: whether it is capturing, and the device it verified; no name when that device
    /// has gone. Set by the app.
    static var source: (() -> (capturing: Bool, name: String?))?

    /// Which microphone the sign should show, as a name or a uid; nil while that is not known yet. The recorder's word
    /// always wins: what was saved can be the microphone of the last dictation.
    static func wanted(recorder: (capturing: Bool, name: String?)?, movedTo: String?, heard: Bool, saved: String?) -> String? {
        if let recorder { return recorder.capturing ? recorder.name : nil }
        return movedTo ?? (heard ? saved : nil)
    }

    /// Without `source`: `AudioCaptureService` writes the device it bound to `flow.lastMicUID` as soon as the engine
    /// runs on it, before the first sound arrives, and a takeover from a silent microphone writes its own key. So the
    /// first level above zero means the first key is true, and a change of the second one means it moved.
    static func follow(level: @escaping () -> Float, defaults: UserDefaults = .standard) async {
        let failover = MicrophoneFailover.rememberedUID(defaults: defaults)
        var shown = ""
        while !Task.isCancelled {
            let moved = MicrophoneFailover.rememberedUID(defaults: defaults)
            let next = Self.wanted(recorder: source?(), movedTo: moved != failover ? moved : nil,
                                   heard: !shown.isEmpty || level() > 0, saved: defaults.string(forKey: "flow.lastMicUID"))
            if let now = source?(), now.capturing, now.name == nil, !shown.isEmpty {
                // The microphone went away and nothing took its place: show none rather than one that is gone.
                shown = ""
                PillMic.shared.rest()
            }
            if let next, !next.isEmpty, next != shown {
                // Asking the audio system can wait on it; never on the main thread.
                let input = await Task.detached(priority: .userInitiated) {
                    let all = MicrophonePreference.inputs()
                    return all.first { $0.uid == next } ?? all.first { $0.name == next }
                }.value
                if Task.isCancelled { return }
                // Not in the list yet (a USB microphone coming back): ask again on the next round.
                if let input {
                    shown = next
                    PillMic.shared.hears(uid: input.uid, name: input.name, transport: input.transport)
                }
            }
            try? await Task.sleep(for: .milliseconds(shown.isEmpty && next == nil ? 60 : 400))
        }
    }
}

/// The microphone kinds, one family: a 10 pt box, one thin line, round ends.
struct PillMicKindGlyph: Shape {
    let kind: PillMicKind

    func path(in rect: CGRect) -> Path {
        let k = min(rect.width, rect.height) / 10
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * k, y: rect.minY + y * k) }
        func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> Path {
            Path(roundedRect: CGRect(x: rect.minX + x * k, y: rect.minY + y * k, width: w * k, height: h * k), cornerRadius: r * k)
        }
        var path = Path()
        switch kind {
        case .laptop:
            path.addPath(box(1.55, 1.7, 6.9, 5, 1.1))
            path.move(to: p(0.4, 8.4)); path.addLine(to: p(9.6, 8.4))
        case .desk:
            path.addPath(box(3.4, 0.5, 3.2, 5.4, 1.6))
            path.move(to: p(1.7, 4.2))
            path.addArc(center: p(5, 4.2), radius: 3.3 * k, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: true)
            path.move(to: p(5, 7.5)); path.addLine(to: p(5, 9.4))
            path.move(to: p(3, 9.4)); path.addLine(to: p(7, 9.4))
        case .earbuds:
            for side in [CGFloat(-1), 1] {
                let head = p(5 + side * 2.5, 3)
                path.addEllipse(in: CGRect(x: head.x - 1.75 * k, y: head.y - 1.75 * k, width: 3.5 * k, height: 3.5 * k))
                path.move(to: p(5 + side * 1.35, 4.4)); path.addLine(to: p(5 + side * 1.35, 9.1))
            }
        case .phone:
            path.addPath(box(2.35, 0.5, 5.3, 9, 1.5))
            path.move(to: p(4.3, 7.8)); path.addLine(to: p(5.7, 7.8))
        case .virtual:
            path.move(to: p(0.4, 5))
            path.addCurve(to: p(5, 5), control1: p(1.9, 0.6), control2: p(3.5, 0.6))
            path.addCurve(to: p(9.6, 5), control1: p(6.5, 9.4), control2: p(8.1, 9.4))
        }
        return path
    }
}

/// A sign as drawn: every kind centred on the same point.
struct PillSignView: View {
    let sign: PillSign
    let ink: Color

    var body: some View {
        switch sign {
        case .mic(let kind):
            PillMicKindGlyph(kind: kind)
                .stroke(ink.opacity(PillToken.micSignInk.now),
                        style: StrokeStyle(lineWidth: PillToken.micSignLine.points, lineCap: .round, lineJoin: .round))
                .frame(width: PillToken.micSignSize.points, height: PillToken.micSignSize.points)
        case .spinner: PillSpokeSpinner(ink: ink)
        case .tone(let tone): PillToneMark(tone: tone, size: PillToken.markSize.points, ink: ink)
        }
    }
}
