import AVFoundation
import Foundation

/// The microphone as it was before any processing, sample for sample next to the saved recording, with the time it was
/// heard. Subtracting what the speakers played only works on that: the recording itself has been filtered and levelled.
final class RawMicTrack: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float]
    private var timeline = SoundTimeline()
    private var usable = true
    private var tuning = DSPTuning.forDevice(.unknown)
    /// The delay found last in this recording. A short remainder is too little to find it again.
    private var known: Int?
    /// Subtracting left too much behind once: the loudspeaker is bending the sound, and it will keep doing that.
    private var bent = false

    /// Fifteen minutes. Longer recordings keep what was cleaned by then and hear the rest as it is.
    private static let limit = 16_000 * 900

    init(leadIn: Int) {
        samples = [Float](repeating: 0, count: leadIn)
        timeline.append(leadIn, at: nil)
    }

    func append(_ block: UnsafeBufferPointer<Float>, at time: Double?, tuning: DSPTuning) {
        lock.withLock {
            self.tuning = tuning
            guard usable, samples.count < Self.limit else { usable = usable && samples.count < Self.limit; return }
            samples.append(contentsOf: block)
            timeline.append(block.count, at: time)
        }
    }

    /// The saved recording went on in another file, so the two no longer run side by side.
    func stop() { lock.withLock { usable = false } }

    var hasTime: Bool { lock.withLock { !timeline.lines.isEmpty } }

    struct Cleaned { var samples: [Float]; var raw: [Float]; var played: [Float]; var delay: SpeakerEcho.Delay; var tookOut: Float; var network = false }

    /// What was played is still this recognisable after subtracting: then the network takes the rest. Measured on 40
    /// dictations over a real and a simulated loudspeaker; from 9 to 13 makes little difference.
    static let leftBehind: Float = 11

    /// `range` of the recording without the sound of the speakers, or nil when none of it is in there.
    func cleaned(_ range: Range<Int>, played source: (samples: [Float], timeline: SoundTimeline)) -> Cleaned? {
        let (raw, lines, start, before, tuning, wasBent): ([Float], [SoundTimeline.Line], Int, Int?, DSPTuning, Bool) = lock.withLock {
            let end = min(range.upperBound, samples.count)
            guard range.lowerBound < end else { return ([], [], 0, nil, self.tuning, false) }
            return (Array(samples[range.lowerBound..<end]), timeline.lines, range.lowerBound, known, self.tuning, bent)
        }
        guard raw.count >= 16_000, !source.samples.isEmpty else { return nil }
        let played = SpeakerSound.align(source.samples, source.timeline, to: lines, start: start, count: raw.count)
        var loudest: Float = 0
        for v in played { loudest = max(loudest, abs(v)) }
        guard loudest > 1e-4 else { return nil }
        var delay = SpeakerEcho.delay(mic: raw, played: played) ?? SpeakerEcho.Delay(samples: 0, strength: 0)
        if delay.strength >= SpeakerEcho.believable {
            lock.withLock { known = delay.samples }
        } else {
            guard let before, delay.strength > 0 else { return nil }
            delay.samples = before
        }
        var clean = SpeakerEcho.remove(played, from: raw, delay: delay.samples)
        var network = false
        if wasBent || (SpeakerEcho.delay(mic: clean, played: played)?.strength ?? 0) >= Self.leftBehind, let net = SpeakerEchoNet.shared {
            let arrived = clean.indices.map { i -> Float in
                let j = i - delay.samples
                return j >= 0 && j < played.count ? played[j] : 0
            }
            clean = net.clean(clean, played: arrived)
            network = true
            if !wasBent { lock.withLock { bent = true } }
        }
        func level(_ x: [Float]) -> Float { (x.reduce(Float(0)) { $0 + $1 * $1 } / Float(max(1, x.count))).squareRoot() + 1e-9 }
        let tookOut = 20 * log10f(level(raw) / level(clean))
        // The same processing the recording had, in the same 100 ms steps, from the first real sound.
        var dsp = CaptureDSP(tuning: tuning)
        var at = clean.firstIndex(where: { $0 != 0 }) ?? clean.count
        clean.withUnsafeMutableBufferPointer { out in
            while at < out.count {
                let n = min(1_600, out.count - at)
                dsp.process(out.baseAddress! + at, frameCount: n)
                at += n
            }
        }
        return Cleaned(samples: clean, raw: raw, played: played, delay: delay, tookOut: tookOut, network: network)
    }
}

/// `SpeakerTap` knows what was played, `RawMicTrack` what was heard, `SpeakerEcho` takes one out of the other. The
/// saved recording is never touched, and whenever any part is missing the dictation is heard exactly as before.
final class SpeakerSound: @unchecked Sendable {
    static let shared = SpeakerSound()
    static let enabledKey = "voice.removeSpeakerSound"
    static let askedKey = "voice.removeSpeakerSound.asked"
    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    private let lock = NSLock()
    private var tracks: [(url: URL, track: RawMicTrack)] = []
    private let work = DispatchQueue(label: "flow.speaker-sound", qos: .utility)

    /// A recording starts. Nil when there is nothing to take out or Flow may not listen.
    func begin(_ url: URL, leadIn: Int) -> RawMicTrack? {
        guard Self.enabled, SpeakerTap.allowed else { return nil }
        let track = RawMicTrack(leadIn: leadIn)
        lock.withLock {
            tracks.append((url, track))
            if tracks.count > 4 { tracks.removeFirst(tracks.count - 4) }
        }
        return track
    }

    /// Called when a dictation starts and every second while it runs: music may start in the middle. Not on the main thread.
    func follow() {
        guard Self.enabled, SpeakerTap.checkAllowed(), DictationAudioDucker.speakersMayBeHeard() else { return }
        SpeakerTap.shared.hold()
    }

    private func track(_ url: URL) -> RawMicTrack? { lock.withLock { tracks.last { $0.url == url }?.track } }

    /// `range` of the recording at `url` (its samples are `saved`), without the speakers when they are in it.
    func clean(_ url: URL, _ saved: [Float], _ range: Range<Int>) -> [Float] {
        let as_is = { range == 0..<saved.count ? saved : Array(saved[range]) }
        guard Self.enabled, let track = track(url), track.hasTime else { return as_is() }
        let began = CFAbsoluteTimeGetCurrent()
        guard let found = track.cleaned(range, played: SpeakerTap.shared.snapshot()) else { return as_is() }
        // Pads at the end were never in the microphone.
        let out = found.samples + [Float](repeating: 0, count: max(0, range.count - found.samples.count))
        let ms = Int((CFAbsoluteTimeGetCurrent() - began) * 1000)
        vlog("[VOICE-ECHO] took the speakers out of \(range.count / 16_000)s: delay \(found.delay.samples / 16) ms, match \(Int(found.delay.strength)), \(String(format: "%.1f", found.tookOut)) dB\(found.network ? " with the network" : ""), \(ms) ms")
        Telemetry.log("speaker.removed", properties: ["seconds": range.count / 16_000, "delay_ms": found.delay.samples / 16,
                                                      "match": Int(found.delay.strength), "db": Int(found.tookOut.rounded()), "ms": ms, "network": found.network])
        keep(found, url: url, start: range.lowerBound)
        return out
    }

    /// The newest stretch of a recording that is still running, for the words on the pill. Keeps and logs nothing.
    func cleanLive(_ url: URL, _ part: [Float], from start: Int) -> [Float] {
        guard Self.enabled, let track = track(url), track.hasTime,
              let found = track.cleaned(start..<(start + part.count), played: SpeakerTap.shared.snapshot()) else { return part }
        return found.samples + [Float](repeating: 0, count: max(0, part.count - found.samples.count))
    }

    /// The recording has been heard.
    func end(_ url: URL) { lock.withLock { tracks.removeAll { $0.url == url } } }

    /// `sound`, laid out so that sample i was handed to the speakers when sample `start + i` of the microphone was heard.
    static func align(_ sound: [Float], _ played: SoundTimeline, to mic: [SoundTimeline.Line], start: Int, count: Int) -> [Float] {
        var out = [Float](repeating: 0, count: count)
        for line in mic {
            let from = max(line.start, start), to = min(line.end, start + count)
            guard from < to else { continue }
            let began = line.time(Double(from)), ended = line.time(Double(to))
            for source in played.lines {
                let a = source.sample(at: began), b = source.sample(at: ended)
                let step = (b - a) / Double(to - from)
                guard step > 0 else { continue }
                // A straight walk through what was played. Between two samples it takes a windowed sinc.
                let low = Double(max(source.start, played.offset)), high = Double(min(source.end, played.offset + sound.count))
                let i0 = max(0, Int(((low - a) / step).rounded(.up))), i1 = min(to - from, Int(((high - a) / step).rounded(.down)))
                guard i0 < i1 else { continue }
                for i in i0..<i1 {
                    let p = a + Double(i) * step - Double(played.offset)
                    out[from - start + i] = sample(sound, at: p)
                }
            }
        }
        return out
    }

    private static let phases = 256, reach = 8
    /// Sixteen points of a windowed sinc for each 256th of a sample.
    private static let sinc: [Float] = (0...phases).flatMap { phase -> [Float] in
        let f = Double(phase) / Double(phases)
        return (0..<(2 * reach)).map { k in
            let x = Double(k - reach + 1) - f
            let w = 0.5 + 0.5 * cos(.pi * x / Double(reach))
            return abs(x) >= Double(reach) ? 0 : Float((x == 0 ? 1 : sin(.pi * x) / (.pi * x)) * w)
        }
    }

    private static func sample(_ sound: [Float], at p: Double) -> Float {
        let base = Int(p.rounded(.down)), phase = Int(((p - Double(base)) * Double(phases)).rounded())
        guard base - reach + 1 >= 0, base + reach < sound.count else {
            return base >= 0 && base < sound.count ? sound[base] : 0
        }
        return sinc.withUnsafeBufferPointer { table in
            sound.withUnsafeBufferPointer { sound in
                var sum: Float = 0
                let row = table.baseAddress! + phase * 2 * reach, at = sound.baseAddress! + base - reach + 1
                for k in 0..<(2 * reach) { sum += row[k] * at[k] }
                return sum
            }
        }
    }

    // MARK: Permission

    @MainActor
    func askOnce(busy: @escaping @MainActor () -> Bool) {
        guard Self.enabled, SpeakerTap.permission == .unknown, !UserDefaults.standard.bool(forKey: Self.askedKey),
              DictationAudioDucker.speakersMayBeHeard() else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            guard !busy(), !UserDefaults.standard.bool(forKey: Self.askedKey) else { return }
            UserDefaults.standard.set(true, forKey: Self.askedKey)
            SpeakerTap.askPermission { Telemetry.signal("speaker.permission", $0 ? "allowed" : "denied", [:]) }
        }
    }

    // MARK: Proof

    /// They stay on this Mac, newest forty.
    private func keep(_ found: RawMicTrack.Cleaned, url: URL, start: Int) {
        work.async {
            let folder = url.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("speaker-sound", isDirectory: true)
            let files = FileManager.default
            try? files.createDirectory(at: folder, withIntermediateDirectories: true)
            let name = url.deletingPathExtension().lastPathComponent + "-\(start / 16_000)s.caf"
            guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 2, interleaved: false),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(found.raw.count)),
                  let file = try? AVAudioFile(forWriting: folder.appendingPathComponent(name), settings: [
                      AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 2,
                      AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false]) else { return }
            buffer.frameLength = AVAudioFrameCount(found.raw.count)
            for (channel, sound) in [found.raw, found.played].enumerated() {
                sound.withUnsafeBufferPointer { buffer.floatChannelData![channel].update(from: $0.baseAddress!, count: sound.count) }
            }
            try? file.write(from: buffer)
            let kept = (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            let old = kept.sorted {
                let date = { (u: URL) in (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast }
                return date($0) > date($1)
            }.dropFirst(40)
            for file in old { try? files.removeItem(at: file) }
        }
    }
}
