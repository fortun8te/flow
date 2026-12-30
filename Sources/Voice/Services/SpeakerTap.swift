import AVFoundation
import CoreAudio
import Foundation

/// Sound with the time of every sample. Devices stamp each buffer; the stamps are fitted with a straight line, which
/// gives the true speed of the device's clock (two clocks run apart by a millisecond in half a minute, enough to spoil
/// a subtraction). A gap, such as a pause, starts a new line.
struct SoundTimeline {
    struct Line {
        var start: Int
        /// The last sample known to belong to this line, exclusive.
        var end: Int
        let first: Double
        // Sums for the fit: x in samples from `start`, y in seconds off the ideal clock.
        var n = 0.0, x = 0.0, y = 0.0, xx = 0.0, xy = 0.0

        mutating func add(_ sample: Int, _ time: Double) {
            let dx = Double(sample - start), dy = time - first - dx / 16_000
            n += 1; x += dx; y += dy; xx += dx * dx; xy += dx * dy
        }

        /// Seconds per sample beyond 1/16000. Only trusted after five seconds; real clocks differ by far less than 0.05%.
        var drift: Double {
            guard end - start > 80_000 else { return 0 }
            let bottom = n * xx - x * x
            guard bottom > 0 else { return 0 }
            let slope = (n * xy - x * y) / bottom
            return abs(slope) * 16_000 < 5e-4 ? slope : 0
        }

        func time(_ sample: Double) -> Double {
            let slope = drift, offset = n > 0 ? (y - slope * x) / n : 0
            let dx = sample - Double(start)
            return first + dx / 16_000 + offset + slope * dx
        }

        func sample(at time: Double) -> Double {
            let slope = drift, offset = n > 0 ? (y - slope * x) / n : 0
            return Double(start) + (time - first - offset) / (1 / 16_000 + slope)
        }
    }

    private(set) var lines: [Line] = []
    private(set) var count = 0

    /// `time`: when the first of these samples was heard or played. Nil: right after the ones before.
    mutating func append(_ samples: Int, at time: Double?) {
        defer { count += samples }
        if let last = lines.indices.last, time == nil || abs(lines[last].time(Double(count)) - time!) < 0.005 {
            lines[last].end = count + samples
            if let time { lines[last].add(count, time) }
        } else if let time {
            var line = Line(start: count, end: count + samples, first: time)
            line.add(count, time)
            lines.append(line)
        }
    }

    mutating func dropFirst(_ samples: Int) {
        guard samples > 0 else { return }
        // Only whole lines go; the sums of the rest stay as they are, so `start` may lie before what is kept.
        lines.removeAll { $0.end <= samples }
        offset += samples
    }
    /// How many samples were dropped from the front since the start. Positions in `lines` keep counting from there.
    private(set) var offset = 0
}

/// What the Mac plays, as one 16 kHz track, straight from the apps and before any speaker. Runs only around
/// dictations while something is playing, never records to disk by itself, and leaves the sound alone.
final class SpeakerTap: @unchecked Sendable {
    static let shared = SpeakerTap()

    private let queue = DispatchQueue(label: "flow.speaker-tap", qos: .userInitiated)
    private let lock = NSLock()
    private var samples: [Float] = []
    private var timeline = SoundTimeline()
    private var tap = AudioObjectID(kAudioObjectUnknown), device = AudioObjectID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?
    private var converter: AVAudioConverter?
    private var ending: DispatchWorkItem?
    private var failures = 0

    private static let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    /// Room speakers play up to two and a half seconds late, so what was played before a recording started matters.
    /// It keeps running this long after the last one.
    static let linger: TimeInterval = 120
    /// The longest stretch kept: the same quarter of an hour the microphone track keeps.
    private static let limit = 16_000 * 900

    var running: Bool { lock.withLock { proc != nil } }

    /// Starts listening, or keeps it going for another `linger` seconds. Returns at once.
    func hold() {
        queue.async { [self] in
            ending?.cancel()
            let end = DispatchWorkItem { [weak self] in self?.close() }
            ending = end
            queue.asyncAfter(deadline: .now() + Self.linger, execute: end)
            guard proc == nil, failures < 3 else { return }
            do { try open(); failures = 0 } catch {
                failures += 1
                close()
                vlog("[VOICE-ECHO] cannot listen to the speakers: \(error.localizedDescription)")
                Telemetry.signal("speaker.tap", "failed", ["code": (error as NSError).code])
            }
        }
    }

    func close() {
        if let proc {
            AudioDeviceStop(device, proc)
            AudioDeviceDestroyIOProcID(device, proc)
        }
        if device != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(device) }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        device = AudioObjectID(kAudioObjectUnknown); tap = AudioObjectID(kAudioObjectUnknown)
        lock.withLock { proc = nil; samples = []; timeline = SoundTimeline() }
        converter = nil
    }

    private func check(_ status: OSStatus, _ what: String) throws {
        guard status == noErr else {
            throw NSError(domain: "SpeakerTap", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "\(what) (\(status))"])
        }
    }

    private func open() throws {
        let wanted = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        wanted.name = "Flow speakers"
        wanted.isPrivate = true
        wanted.muteBehavior = .unmuted
        try check(AudioHardwareCreateProcessTap(wanted, &tap), "tap")
        // The tap alone, without the output device: with it, that device would count as playing for as long as Flow
        // listens, and the check for music under a recording would always say yes.
        let parts: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Flow speakers",
            kAudioAggregateDeviceUIDKey: "com.fortun8te.flow.speakers." + UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: wanted.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]],
        ]
        try check(AudioHardwareCreateAggregateDevice(parts as CFDictionary, &device), "device")
        var layout = AudioStreamBasicDescription(), size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        try check(AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &layout), "format")
        guard let format = AVAudioFormat(streamDescription: &layout), format.commonFormat == .pcmFormatFloat32,
              let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: mono, to: Self.target) else {
            throw NSError(domain: "SpeakerTap", code: -1, userInfo: [NSLocalizedDescriptionKey: "unknown sound format"])
        }
        self.converter = converter
        var made: AudioDeviceIOProcID?
        try check(AudioDeviceCreateIOProcIDWithBlock(&made, device, queue) { [weak self] now, input, inputTime, _, _ in
            let stamp = inputTime.pointee.mFlags.contains(.hostTimeValid) ? inputTime.pointee.mHostTime : now.pointee.mHostTime
            self?.take(input, mono: mono, at: AVAudioTime.seconds(forHostTime: stamp))
        }, "reader")
        lock.withLock { proc = made }
        try check(AudioDeviceStart(device, made), "start")
        vlog("[VOICE-ECHO] listening to what the speakers play")
    }

    private func take(_ input: UnsafePointer<AudioBufferList>, mono: AVAudioFormat, at time: Double) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let first = buffers.first, first.mNumberChannels > 0, let converter else { return }
        let frames = Int(first.mDataByteSize) / MemoryLayout<Float>.size / Int(first.mNumberChannels)
        guard frames > 0, let sound = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(frames)),
              let out = sound.floatChannelData?[0] else { return }
        sound.frameLength = AVAudioFrameCount(frames)
        memset(out, 0, frames * MemoryLayout<Float>.size)
        var channels = 0
        for buffer in buffers {
            guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let wide = Int(buffer.mNumberChannels)
            channels += wide
            for i in 0..<min(frames, Int(buffer.mDataByteSize) / 4 / max(1, wide)) {
                for c in 0..<wide { let v = data[i * wide + c]; if v.isFinite { out[i] += v } }
            }
        }
        if channels > 1 { for i in 0..<frames { out[i] /= Float(channels) } }
        guard let small = AudioCaptureService.resample(sound, with: converter, to: Self.target),
              small.frameLength > 0, let data = small.floatChannelData?[0] else { return }
        lock.withLock {
            guard proc != nil else { return }
            samples.append(contentsOf: UnsafeBufferPointer(start: data, count: Int(small.frameLength)))
            timeline.append(Int(small.frameLength), at: time)
            if samples.count > Self.limit + 16_000 * 60 {
                let extra = samples.count - Self.limit
                samples.removeFirst(extra)
                timeline.dropFirst(extra)
            }
        }
    }

    /// Everything played, for reading outside the audio thread.
    func snapshot() -> (samples: [Float], timeline: SoundTimeline) { lock.withLock { (samples, timeline) } }

    /// For tests: a played sound that did not come from the Mac.
    func load(_ sound: [Float], timeline: SoundTimeline) { lock.withLock { samples = sound; self.timeline = timeline } }

    // MARK: Permission

    /// macOS asks once whether Flow may hear system audio. Until then the tap gives silence.
    enum Permission { case allowed, denied, unknown }

    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int32
    private typealias Request = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void
    nonisolated(unsafe) private static let tcc = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)
    private static let service = "kTCCServiceAudioCapture" as CFString

    static var permission: Permission {
        guard let tcc, let call = dlsym(tcc, "TCCAccessPreflight") else { return .unknown }
        switch unsafeBitCast(call, to: Preflight.self)(service, nil) {
        case 0: return .allowed
        case 1: return .denied
        default: return .unknown
        }
    }

    nonisolated(unsafe) private static var granted = false
    private static let grantedLock = NSLock()
    /// The last answer, without asking macOS again: a recording start must not wait on it.
    static var allowed: Bool { grantedLock.withLock { granted } }
    @discardableResult
    static func checkAllowed() -> Bool {
        if allowed { return true }
        let now = permission == .allowed
        grantedLock.withLock { granted = now }
        return now
    }

    static func askPermission(_ answer: @escaping @Sendable (Bool) -> Void) {
        guard let tcc, let call = dlsym(tcc, "TCCAccessRequest") else { return answer(false) }
        unsafeBitCast(call, to: Request.self)(service, nil) { answer($0) }
    }
}
