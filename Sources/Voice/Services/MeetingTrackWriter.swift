import AVFoundation
import Foundation

/// Written as `Audio/tracks-<stamp>-<id>.wav` beside `meeting-<stamp>-<id>.wav`, 16 kHz 16-bit stereo (~230 MB an
/// hour). The notes worker uses it to label "You" and "Others" reliably.
///
/// Best effort by design: any failure here stops this file only and never touches the mixed recording.
final class MeetingTrackWriter {
    private let queue = DispatchQueue(label: "voice.meeting.trackwrite", qos: .utility)
    private let lock = NSLock()
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 2, interleaved: false)!
    private var file: AVAudioFile?
    private var pendingBlocks = 0
    private var expectedFrames: Int64 = 0
    private let blockLimit = 256
    private(set) var url: URL?

    static func url(forMixed mixed: URL) -> URL? {
        let name = mixed.lastPathComponent
        guard name.hasPrefix("meeting-") else { return nil }
        return mixed.deletingLastPathComponent().appendingPathComponent("tracks-" + name.dropFirst("meeting-".count))
    }

    func open(forMixed mixed: URL) {
        close()
        guard let target = Self.url(forMixed: mixed) else { return }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        do {
            let f = try AVAudioFile(forWriting: target, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            lock.lock(); file = f; url = target; pendingBlocks = 0; expectedFrames = 0; lock.unlock()
            print("[AUDIO-PERSIST] meeting tracks writer opened → \(target.lastPathComponent)")
        } catch {
            print("[AUDIO-PERSIST] tracks writer failed to open (mixed recording unaffected): \(error.localizedDescription)")
            lock.lock(); file = nil; url = nil; lock.unlock()
        }
    }

    /// `mic` and `system` are the aligned, unprocessed timeline frames (same length from the mixer).
    func append(mic: [Float], system: [Float]) {
        let count = mic.count
        lock.lock()
        guard url != nil else { lock.unlock(); return }
        // Never shorten one side and shift every subsequent speaker timestamp.
        guard count == system.count else { file = nil; lock.unlock(); return }
        guard count > 0 else { lock.unlock(); return }
        expectedFrames += Int64(count)
        guard file != nil, pendingBlocks < blockLimit else {
            if file != nil {
                print("[AUDIO-PERSIST] tracks writer is behind; closing it (mixed recording unaffected)")
                file = nil
            }
            lock.unlock()
            return
        }
        // Publish the queued write before close can start draining.
        pendingBlocks += 1
        defer { lock.unlock() }
        let format = self.format
        queue.async { [weak self] in
            guard let self else { return }
            defer { self.lock.lock(); self.pendingBlocks -= 1; self.lock.unlock() }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
                  let channels = buffer.floatChannelData else {
                self.lock.lock(); self.file = nil; self.lock.unlock()
                return
            }
            buffer.frameLength = AVAudioFrameCount(count)
            mic.withUnsafeBufferPointer { src in
                for i in 0..<count { channels[0][i] = max(-1, min(1, src[i])) }
            }
            system.withUnsafeBufferPointer { src in
                for i in 0..<count { channels[1][i] = max(-1, min(1, src[i])) }
            }
            self.lock.lock(); let live = self.file; self.lock.unlock()
            do { try live?.write(from: buffer) } catch {
                print("[AUDIO-PERSIST] tracks write failed (mixed recording unaffected): \(error.localizedDescription)")
                self.lock.lock(); self.file = nil; self.lock.unlock()
            }
        }
    }

    /// Flush and close. A partial recording must never be offered as complete.
    @discardableResult
    func close() -> URL? {
        lock.lock()
        let candidate = url
        let expected = expectedFrames
        url = nil
        lock.unlock()
        queue.sync { }
        lock.lock()
        let target = file == nil ? nil : candidate
        file = nil
        lock.unlock()
        guard let target, expected > 0,
              let saved = try? AVAudioFile(forReading: target),
              saved.processingFormat.channelCount == 2, saved.processingFormat.sampleRate == 16_000,
              saved.length == expected else { return nil }
        return target
    }
}
