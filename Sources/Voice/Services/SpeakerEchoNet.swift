import Accelerate
import Foundation

/// The second step against sound from the speakers: a small network that hears the microphone and what was played,
/// and keeps the voice. `SpeakerEcho` subtracts exactly, but only what reached the microphone in a straight line; a
/// loudspeaker that is turned up bends the sound, and that part stays.
///
/// It is DTLN-aec (512 units, MIT licence), the one the meeting notes already use, written out here in plain matrix
/// multiplications so that a dictation needs no Python. Its 41 MB are mapped from disk and only touched while music
/// or a voice is playing.
///
/// Speed: 41 MB of weights for every 8 ms of sound would be read from memory over and over. So one layer goes over the
/// whole recording before the next begins, and pieces of the recording go through side by side.
final class SpeakerEchoNet: @unchecked Sendable {
    static let rate = 16_000, frame = 512, hop = 128, units = 512, bins = 257
    static let file = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Application Support/VOICE/Runtimes/meeting-audio/models/echo-512.f32")

    /// Nil when the weights are not on this Mac: then the first step is all there is.
    static let shared = SpeakerEchoNet(file)

    /// Every piece is this long and starts this much earlier, so the network has got used to the room by then.
    private static let piece = 3 * rate / 2, warm = 3 * rate / 2

    private let data: Data
    private struct Norm { let gain, offset: Int }
    private struct Memory { let input, state, bias: Int; let width: Int }
    private struct Layer { let weight, bias: Int; let width: Int }
    private let normMic1, normPlayed1, normMic2, normPlayed2: Norm
    private let memory1, memory2, memory3, memory4: Memory
    private let mask1, mask2: Layer
    private let encode, decode: Int

    init?(_ url: URL) {
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return nil }
        self.data = data
        var at = 0
        func take(_ count: Int) -> Int { defer { at += count }; return at }
        func norm(_ n: Int) -> Norm { Norm(gain: take(n), offset: take(n)) }
        func memory(_ n: Int) -> Memory {
            Memory(input: take(n * 4 * Self.units), state: take(Self.units * 4 * Self.units), bias: take(4 * Self.units), width: n)
        }
        func layer(_ n: Int) -> Layer { Layer(weight: take(Self.units * n), bias: take(n), width: n) }
        normMic1 = norm(Self.bins); normPlayed1 = norm(Self.bins)
        memory1 = memory(2 * Self.bins); memory2 = memory(Self.units); mask1 = layer(Self.bins)
        encode = take(Self.frame * Self.units)
        normMic2 = norm(Self.units); normPlayed2 = norm(Self.units)
        memory3 = memory(2 * Self.units); memory4 = memory(Self.units); mask2 = layer(Self.units)
        decode = take(Self.units * Self.frame)
        guard data.count == at * 4 else { return nil }
    }

    /// `mic` without what was `played`. The two run side by side: `played[i]` arrived at the microphone in `mic[i]`.
    func clean(_ mic: [Float], played: [Float]) -> [Float] {
        guard mic.count >= Self.frame, played.count == mic.count else { return mic }
        let starts = Array(stride(from: 0, to: mic.count, by: Self.piece))
        let batch = starts.count, before = Self.frame - Self.hop
        // Sample 0 of a lane is sample `start - warm - before` of the recording.
        let lane = Self.warm + min(Self.piece, mic.count) + before + Self.frame + Self.hop
        var near = [Float](repeating: 0, count: batch * lane), far = near, out = near
        for (b, start) in starts.enumerated() {
            let origin = start - Self.warm - before
            for i in max(0, -origin)..<lane where origin + i < mic.count {
                near[b * lane + i] = mic[origin + i]
                far[b * lane + i] = played[origin + i]
            }
        }
        data.withUnsafeBytes { raw in
            Run(net: self, w: raw.bindMemory(to: Float.self).baseAddress!, lanes: batch, steps: (lane - Self.frame) / Self.hop + 1)
                .go(near, far, &out, lane: lane)
        }
        var result = [Float](repeating: 0, count: mic.count)
        let blend = 160
        for (b, start) in starts.enumerated() {
            let end = min(start + Self.piece, mic.count), offset = b * lane - (start - Self.warm - before)
            for i in start..<end { result[i] = out[offset + i] }
            // Ten milliseconds from one piece into the next.
            if b > 0 {
                let last = (b - 1) * lane - (starts[b - 1] - Self.warm - before)
                for i in start..<min(start + blend, end) where last + i < b * lane {
                    let k = (Float(i - start) + 0.5) / Float(blend)
                    result[i] = k * out[offset + i] + (1 - k) * out[last + i]
                }
            }
        }
        return result
    }

    /// One call. A table has a row for every step of every lane: all lanes of step 0, then all lanes of step 1.
    private struct Run {
        let net: SpeakerEchoNet, w: UnsafePointer<Float>, lanes: Int, steps: Int
        var rows: Int { lanes * steps }

        func go(_ near: [Float], _ far: [Float], _ out: inout [Float], lane: Int) {
            let setup = vDSP_create_fftsetup(9, FFTRadix(kFFTRadix2))!
            defer { vDSP_destroy_fftsetup(setup) }
            var real = Table(rows, bins), imag = Table(rows, bins), mic = Table(rows, bins), played = Table(rows, bins)
            var other = Table(2, bins), sent = Table(rows, frame)
            each { row, start in
                let from = start.lane * lane + start.step * hop
                near.withUnsafeBufferPointer { near in far.withUnsafeBufferPointer { far in
                    real.edit(row) { re in imag.edit(row) { im in
                        spectrum(near.baseAddress! + from, re, im, setup)
                        mic.edit(row) { loudness(re, im, $0) }
                    } }
                    other.edit(0) { re in
                        spectrum(far.baseAddress! + from, re, re + bins, setup)
                        played.edit(row) { loudness(re, re + bins, $0) }
                    }
                    sent.edit(row) { $0.update(from: far.baseAddress! + from, count: frame) }
                } }
            }
            // First network: which frequencies to keep.
            var h = remember(remember(joined(mic.values, net.normMic1, played.values, net.normPlayed1, bins), net.memory1), net.memory2)
            let mask = apply(h, net.mask1)
            vDSP.multiply(real.values, mask, result: &real.values)
            vDSP.multiply(imag.values, mask, result: &imag.values)
            var guess = Table(rows, frame)
            for row in 0..<rows { real.edit(row) { re in imag.edit(row) { im in guess.edit(row) { sound(re, im, $0, setup) } } } }
            // Second network: the same on the sound itself.
            var heard = multiply(guess.values, frame, net.encode, units)
            let known = multiply(sent.values, frame, net.encode, units)
            h = remember(remember(joined(heard, net.normMic2, known, net.normPlayed2, units), net.memory3), net.memory4)
            vDSP.multiply(heard, apply(h, net.mask2), result: &heard)
            let block = multiply(heard, units, net.decode, frame)
            out.withUnsafeMutableBufferPointer { out in block.withUnsafeBufferPointer { block in
                each { row, start in
                    let to = out.baseAddress! + start.lane * lane + start.step * hop
                    vDSP_vadd(to, 1, block.baseAddress! + row * frame, 1, to, 1, vDSP_Length(frame))
                }
            } }
        }

        private struct Table {
            var values: [Float]
            let width: Int
            init(_ rows: Int, _ width: Int) { values = [Float](repeating: 0, count: rows * width); self.width = width }
            mutating func edit(_ row: Int, _ body: (UnsafeMutablePointer<Float>) -> Void) {
                values.withUnsafeMutableBufferPointer { body($0.baseAddress! + row * width) }
            }
        }

        private func each(_ body: (Int, (step: Int, lane: Int)) -> Void) {
            for step in 0..<steps { for lane in 0..<lanes { body(step * lanes + lane, (step, lane)) } }
        }

        private func gemm(_ from: UnsafePointer<Float>, _ count: Int, _ inputs: Int, _ weights: UnsafePointer<Float>, _ outputs: Int,
                          _ to: UnsafeMutablePointer<Float>, keep: Float) {
            cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, Int32(count), Int32(outputs), Int32(inputs), 1, from, Int32(inputs),
                        weights, Int32(outputs), keep, to, Int32(outputs))
        }

        private func multiply(_ from: [Float], _ inputs: Int, _ weights: Int, _ outputs: Int) -> [Float] {
            var to = [Float](repeating: 0, count: rows * outputs)
            gemm(from, rows, inputs, w + weights, outputs, &to, keep: 0)
            return to
        }

        private func sigmoid(_ x: UnsafeMutablePointer<Float>, _ count: Int) {
            var half: Float = 0.5, n = Int32(count)
            vDSP_vsmul(x, 1, &half, x, 1, vDSP_Length(count))
            vvtanhf(x, x, &n)
            vDSP_vsmsa(x, 1, &half, &half, x, 1, vDSP_Length(count))
        }

        /// An LSTM over all steps: the gates lie in the order in, forget, new, out.
        private func remember(_ input: [Float], _ m: Memory) -> [Float] {
            var gates = multiply(input, m.width, m.input, 4 * units)
            var h = [Float](repeating: 0, count: rows * units), c = [Float](repeating: 0, count: lanes * units)
            gates.withUnsafeMutableBufferPointer { gates in h.withUnsafeMutableBufferPointer { h in c.withUnsafeMutableBufferPointer { c in
                for step in 0..<steps {
                    let g = gates.baseAddress! + step * lanes * 4 * units, now = h.baseAddress! + step * lanes * units
                    if step > 0 { gemm(now - lanes * units, lanes, units, w + m.state, 4 * units, g, keep: 1) }
                    for lane in 0..<lanes {
                        let g = g + lane * 4 * units, h = now + lane * units, c = c.baseAddress! + lane * units
                        vDSP_vadd(g, 1, w + m.bias, 1, g, 1, vDSP_Length(4 * units))
                        var n = Int32(units)
                        vvtanhf(g + 2 * units, g + 2 * units, &n)
                        sigmoid(g, 2 * units)
                        sigmoid(g + 3 * units, units)
                        vDSP_vmma(g, 1, g + 2 * units, 1, g + units, 1, c, 1, c, 1, vDSP_Length(units))
                        vvtanhf(h, c, &n)
                        vDSP_vmul(h, 1, g + 3 * units, 1, h, 1, vDSP_Length(units))
                    }
                }
            } } }
            return h
        }

        private func apply(_ input: [Float], _ layer: Layer) -> [Float] {
            var out = multiply(input, units, layer.weight, layer.width)
            out.withUnsafeMutableBufferPointer { out in
                let out = out.baseAddress!
                for row in 0..<rows { vDSP_vadd(out + row * layer.width, 1, w + layer.bias, 1, out + row * layer.width, 1, vDSP_Length(layer.width)) }
                sigmoid(out, rows * layer.width)
            }
            return out
        }

        /// Both sounds, each row brought to the same level, side by side.
        private func joined(_ mic: [Float], _ a: Norm, _ played: [Float], _ b: Norm, _ width: Int) -> [Float] {
            var out = [Float](repeating: 0, count: rows * 2 * width)
            out.withUnsafeMutableBufferPointer { out in
                for (side, x, norm) in [(0, mic, a), (1, played, b)] {
                    x.withUnsafeBufferPointer { x in
                        for row in 0..<rows {
                            let from = x.baseAddress! + row * width, to = out.baseAddress! + (2 * row + side) * width, n = vDSP_Length(width)
                            var mean: Float = 0, square: Float = 0
                            vDSP_meanv(from, 1, &mean, n)
                            var minus = -mean
                            vDSP_vsadd(from, 1, &minus, to, 1, n)
                            vDSP_measqv(to, 1, &square, n)
                            var scale = 1 / (square + 1e-7).squareRoot()
                            vDSP_vsmul(to, 1, &scale, to, 1, n)
                            vDSP_vma(to, 1, w + norm.gain, 1, w + norm.offset, 1, to, 1, n)
                        }
                    }
                }
            }
            return out
        }

        private func loudness(_ re: UnsafePointer<Float>, _ im: UnsafePointer<Float>, _ out: UnsafeMutablePointer<Float>) {
            var n = Int32(bins), floor: Float = 1e-7
            vDSP_vmma(re, 1, re, 1, im, 1, im, 1, out, 1, vDSP_Length(bins))
            vDSP_vsadd(out, 1, &floor, out, 1, vDSP_Length(bins))
            vvlogf(out, out, &n)
        }

        private func spectrum(_ x: UnsafePointer<Float>, _ re: UnsafeMutablePointer<Float>, _ im: UnsafeMutablePointer<Float>, _ setup: FFTSetup) {
            var split = DSPSplitComplex(realp: re, imagp: im), half: Float = 0.5
            x.withMemoryRebound(to: DSPComplex.self, capacity: frame / 2) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(frame / 2)) }
            vDSP_fft_zrip(setup, &split, 1, 9, FFTDirection(FFT_FORWARD))
            vDSP_vsmul(re, 1, &half, re, 1, vDSP_Length(frame / 2))
            vDSP_vsmul(im, 1, &half, im, 1, vDSP_Length(frame / 2))
            re[frame / 2] = im[0]; im[frame / 2] = 0; im[0] = 0
        }

        private func sound(_ re: UnsafeMutablePointer<Float>, _ im: UnsafeMutablePointer<Float>, _ out: UnsafeMutablePointer<Float>, _ setup: FFTSetup) {
            im[0] = re[frame / 2]
            var split = DSPSplitComplex(realp: re, imagp: im), scale = 1 / Float(frame)
            vDSP_fft_zrip(setup, &split, 1, 9, FFTDirection(FFT_INVERSE))
            out.withMemoryRebound(to: DSPComplex.self, capacity: frame / 2) { vDSP_ztoc(&split, 1, $0, 2, vDSP_Length(frame / 2)) }
            vDSP_vsmul(out, 1, &scale, out, 1, vDSP_Length(frame))
        }

        private var units: Int { SpeakerEchoNet.units }
        private var bins: Int { SpeakerEchoNet.bins }
        private var frame: Int { SpeakerEchoNet.frame }
        private var hop: Int { SpeakerEchoNet.hop }
    }
}
