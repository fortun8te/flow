import AVFoundation
import Foundation

/// Keeps the two sides of a meeting apart: the user's microphone on the left, the call's sound on the right, aligned on the
/// same clock as the mixed recording. Written as `Audio/tracks-<stamp>-<id>.wav` beside `meeting-<stamp>-<id>.wav`,
/// 16 kHz 16-bit stereo (~230 MB an hour). The notes worker uses it to label "You" and "Others" reliably.
///
/// Best effort by design: any failure here stops this file only and never touches the mixed recording.
/// The name does not start with "meeting-", so orphan recovery never imports it as a second meeting. 30 Nov 2026.
final class MeetingTrackWriter {
    private let queue = DispatchQueue(label: "voice.meeting.trackwrite", qos: .utility)
    private let lock = NSLock()
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 2, interleaved: false)!
    private var file: AVAudioFile?
    private var pendingBlocks = 0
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
            lock.lock(); file = f; url = target; pendingBlocks = 0; lock.unlock()
            print("[AUDIO-PERSIST] meeting tracks writer opened → \(target.lastPathComponent)")
        } catch {
            print("[AUDIO-PERSIST] tracks writer failed to open (mixed recording unaffected): \(error.localizedDescription)")
            lock.lock(); file = nil; url = nil; lock.unlock()
        }
    }

    /// `mic` and `system` are the aligned, unprocessed timeline frames (same length from the mixer).
    func append(mic: [Float], system: [Float]) {
        let count = min(mic.count, system.count)
        guard count > 0 else { return }
        lock.lock()
        guard file != nil, pendingBlocks < blockLimit else {
            if file != nil {
                print("[AUDIO-PERSIST] tracks writer is behind; closing it (mixed recording unaffected)")
                file = nil
            }
            lock.unlock()
            return
        }
        pendingBlocks += 1
        lock.unlock()
        let format = self.format
        queue.async { [weak self] in
            guard let self else { return }
            defer { self.lock.lock(); self.pendingBlocks -= 1; self.lock.unlock() }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
                  let channels = buffer.floatChannelData else { return }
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

    /// Flush and close. Returns the file when it holds audio.
    @discardableResult
    func close() -> URL? {
        queue.sync { }
        lock.lock()
        let target = url
        file = nil
        lock.unlock()
        guard let target, let size = (try? target.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > 4096 else { return nil }
        return target
    }
}
