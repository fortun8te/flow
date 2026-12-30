import Accelerate

/// Takes what the Mac was playing back out of a microphone recording.
///
/// Flow knows exactly what was played, so it can work out how that sound reached the microphone (delay, room,
/// loudspeaker) and subtract it, which a filter on the recording alone cannot do. When the sound played is not in the
/// recording (headphones, volume off), nothing is changed.
enum SpeakerEcho {
    static let rate = 16_000
    /// 32 ms windows, 8 ms apart, and the last 24 of them: an echo path of about 190 ms.
    static let window = 512, hop = 128, taps = 24
    /// The filter starts this much before the delay that was found, so an early first reflection still fits.
    static let lead = 320
    /// The filter is worked out anew for every 8 s, because clocks drift and people move.
    static let block = 1_000
    /// Where the echo may be: a little before the sound was played (timestamps are not exact) to 2.5 s after it, which
    /// is what room speakers over AirPlay need.
    static let earliest = -1_600, latest = 40_000

    struct Delay: Equatable {
        var samples: Int
        /// The height of the match above its surroundings, in standard deviations. Chance reaches about 5.
        var strength: Float
    }

    static let believable: Float = 9

    /// How long after it was played the sound reached the microphone, by correlation of the two with every frequency
    /// counted equally. `played[i]` was handed to the speakers when `mic[i]` was recorded.
    static func delay(mic: [Float], played: [Float]) -> Delay? {
        let count = min(mic.count, played.count)
        guard count >= rate / 2 else { return nil }
        let log2n = vDSP_Length(ceil(log2(Double(count + latest - earliest))))
        let size = 1 << Int(log2n), half = size / 2
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return nil }
        defer { vDSP_destroy_fftsetup(setup) }
        var (mr, mi) = spectrum(mic, count: count, half: half, log2n: log2n, setup: setup)
        let (pr, pi) = spectrum(played, count: count, half: half, log2n: log2n, setup: setup)
        // 200 Hz to 6 kHz: below is rumble, above there is little from either side.
        let low = 200 * size / rate, high = min(half - 1, 6_000 * size / rate)
        // Whitening by the average level around each frequency keeps a held note from looking like a match everywhere.
        for k in 0..<half {
            guard k >= low, k <= high else { mr[k] = 0; mi[k] = 0; continue }
            let re = mr[k] * pr[k] + mi[k] * pi[k], im = mi[k] * pr[k] - mr[k] * pi[k]
            let size = (re * re + im * im).squareRoot() + 1e-20
            mr[k] = re / size; mi[k] = im / size
        }
        var out = [Float](repeating: 0, count: size)
        mr.withUnsafeMutableBufferPointer { r in mi.withUnsafeMutableBufferPointer { i in
            var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
            vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_INVERSE))
            out.withUnsafeMutableBytes { vDSP_ztoc(&split, 1, $0.bindMemory(to: DSPComplex.self).baseAddress!, 2, vDSP_Length(half)) }
        } }
        var best = 0, top: Float = 0, sum: Float = 0
        let lags = earliest..<min(latest, count - rate / 4)
        guard lags.count > rate / 4 else { return nil }
        // Three neighbours together: the peak is spread by the room and never sits exactly on a sample.
        for lag in lags {
            let at = { (l: Int) -> Float in let v = out[(l + size) % size]; return v * v }
            let power = at(lag - 1) + at(lag) + at(lag + 1)
            sum += power
            if power > top { top = power; best = lag }
        }
        let typical = sum / Float(lags.count)
        guard typical > 0 else { return nil }
        return Delay(samples: best, strength: (top / typical * 3).squareRoot())
    }

    private static func spectrum(_ x: [Float], count: Int, half: Int, log2n: vDSP_Length, setup: FFTSetup) -> ([Float], [Float]) {
        var padded = [Float](repeating: 0, count: half * 2)
        padded.replaceSubrange(0..<count, with: x[0..<count])
        var re = [Float](repeating: 0, count: half), im = re
        re.withUnsafeMutableBufferPointer { r in im.withUnsafeMutableBufferPointer { i in
            var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
            padded.withUnsafeBytes { vDSP_ctoz($0.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(half)) }
            vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
        } }
        return (re, im)
    }

    /// `mic` without the sound in `played`, which reached it `delay` samples later.
    static func remove(_ played: [Float], from mic: [Float], delay: Int) -> [Float] {
        guard !mic.isEmpty else { return mic }
        let shift = delay - lead
        let moved = (0..<mic.count).map { i -> Float in
            let j = i - shift
            return j >= 0 && j < played.count ? played[j] : 0
        }
        guard let setup = vDSP_create_fftsetup(9, FFTRadix(kFFTRadix2)) else { return mic }
        defer { vDSP_destroy_fftsetup(setup) }
        var heard = Frames(mic, setup: setup)
        let sent = Frames(moved, setup: setup)
        heard.values.withUnsafeMutableBufferPointer { out in
            let target = Shared(out.baseAddress!)
            sent.values.withUnsafeBufferPointer { source in
                let source = Shared(UnsafeMutablePointer(mutating: source.baseAddress!))
                // Bin 0 carries 0 Hz and 8 kHz packed together; neither holds speech.
                DispatchQueue.concurrentPerform(iterations: window / 2 - 1) { index in
                    cancel(bin: index + 1, count: heard.count, heard: target.pointer, sent: source.pointer)
                }
            }
        }
        return heard.sound(length: mic.count, setup: setup)
    }

    private struct Shared: @unchecked Sendable {
        let pointer: UnsafeMutablePointer<DSPComplex>
        init(_ pointer: UnsafeMutablePointer<DSPComplex>) { self.pointer = pointer }
    }

    /// One frequency: the weights of the last `taps` frames played that explain the most of what was heard.
    private static func cancel(bin: Int, count: Int, heard: UnsafeMutablePointer<DSPComplex>, sent: UnsafeMutablePointer<DSPComplex>) {
        let mic = heard + bin * count, ref = sent + bin * count
        var loud: Float = 0
        ref.withMemoryRebound(to: Float.self, capacity: count * 2) { vDSP_svesq($0, 1, &loud, vDSP_Length(count * 2)) }
        guard loud > 1e-9 else { return }
        var starts = Array(stride(from: 0, to: count, by: block))
        if starts.count > 1, count - starts.last! < block / 2 { starts.removeLast() }
        for (n, start) in starts.enumerated() {
            let end = n + 1 < starts.count ? starts[n + 1] : count
            solve(mic: mic, ref: ref, start: start, count: end - start)
        }
    }

    private static func solve(mic: UnsafeMutablePointer<DSPComplex>, ref: UnsafeMutablePointer<DSPComplex>, start: Int, count: Int) {
        let n = min(taps, count / 12)
        guard n > 0 else { return }
        let zero = DSPComplex(real: 0, imag: 0)
        // Column l is what was played l frames earlier.
        let sent = UnsafeMutablePointer<DSPComplex>.allocate(capacity: count * n)
        let weighted = UnsafeMutablePointer<DSPComplex>.allocate(capacity: count * n)
        let target = UnsafeMutablePointer<DSPComplex>.allocate(capacity: count)
        let left = UnsafeMutablePointer<DSPComplex>.allocate(capacity: count)
        let weight = UnsafeMutablePointer<Float>.allocate(capacity: count)
        defer { sent.deallocate(); weighted.deallocate(); target.deallocate(); left.deallocate(); weight.deallocate() }
        for l in 0..<n {
            for t in 0..<count { sent[l * count + t] = start + t - l >= 0 ? ref[start + t - l] : zero }
        }
        let want = mic + start
        left.update(from: want, count: count)
        func scale(_ from: UnsafeMutablePointer<DSPComplex>, _ to: UnsafeMutablePointer<DSPComplex>) {
            from.withMemoryRebound(to: Float.self, capacity: count * 2) { a in
                to.withMemoryRebound(to: Float.self, capacity: count * 2) { b in
                    vDSP_vmul(a, 2, weight, 1, b, 2, vDSP_Length(count))
                    vDSP_vmul(a + 1, 2, weight, 1, b + 1, 2, vDSP_Length(count))
                }
            }
        }
        var gram = [DSPComplex](repeating: zero, count: n * n), x = [DSPComplex](repeating: zero, count: n)
        var one = DSPComplex(real: 1, imag: 0), minus = DSPComplex(real: -1, imag: 0), none = zero
        for _ in 0..<3 {
            var mean: Float = 0
            for t in 0..<count {
                var p: Float = 0
                for s in max(0, t - 2)...min(count - 1, t + 2) { p += left[s].real * left[s].real + left[s].imag * left[s].imag }
                weight[t] = p / 5
                mean += p / 5
            }
            mean /= Float(count)
            guard mean > 0 else { return }
            for t in 0..<count { weight[t] = (1 / (weight[t] + 1e-3 * mean + 1e-12)).squareRoot() }
            for l in 0..<n { scale(sent + l * count, weighted + l * count) }
            scale(want, target)
            // The normal equations: gram = AᴴA, x = Aᴴb.
            cblas_cherk(CblasColMajor, CblasUpper, CblasConjTrans, Int32(n), Int32(count), 1, weighted, Int32(count), 0, &gram, Int32(n))
            cblas_cgemv(CblasColMajor, CblasConjTrans, Int32(count), Int32(n), &one, weighted, Int32(count), target, 1, &none, &x, 1)
            guard cholesky(&gram, &x, n) else { return }
            left.update(from: want, count: count)
            cblas_cgemv(CblasColMajor, CblasNoTrans, Int32(count), Int32(n), &minus, sent, Int32(count), x, 1, &one, left, 1)
        }
        want.update(from: left, count: count)
    }

    /// Solves gram · x = x in place. The upper half by columns is, read by rows, the conjugate of the lower half.
    private static func cholesky(_ gram: inout [DSPComplex], _ x: inout [DSPComplex], _ n: Int) -> Bool {
        // A little on the diagonal keeps silence and pure tones solvable.
        var trace: Float = 0
        for i in 0..<n { trace += gram[i * n + i].real }
        guard trace > 0, trace.isFinite else { return false }
        let ridge = 1e-3 * trace / Float(n) + 1e-9
        for i in 0..<n {
            gram[i * n + i].real += ridge
            for j in 0..<i { gram[i * n + j].imag = -gram[i * n + j].imag }
        }
        for i in 0..<n {
            for j in 0...i {
                var v = gram[i * n + j]
                for k in 0..<j {
                    let p = gram[i * n + k], q = gram[j * n + k]
                    v.real -= p.real * q.real + p.imag * q.imag
                    v.imag -= p.imag * q.real - p.real * q.imag
                }
                if i == j {
                    guard v.real > 0 else { return false }
                    gram[i * n + i] = DSPComplex(real: v.real.squareRoot(), imag: 0)
                } else {
                    let d = gram[j * n + j].real
                    gram[i * n + j] = DSPComplex(real: v.real / d, imag: v.imag / d)
                }
            }
        }
        for i in 0..<n {
            var v = x[i]
            for k in 0..<i {
                let p = gram[i * n + k]
                v.real -= p.real * x[k].real - p.imag * x[k].imag
                v.imag -= p.real * x[k].imag + p.imag * x[k].real
            }
            x[i] = DSPComplex(real: v.real / gram[i * n + i].real, imag: v.imag / gram[i * n + i].real)
        }
        for i in stride(from: n - 1, through: 0, by: -1) {
            var v = x[i]
            for k in stride(from: i + 1, to: n, by: 1) {
                let p = gram[k * n + i]
                v.real -= p.real * x[k].real + p.imag * x[k].imag
                v.imag -= p.real * x[k].imag - p.imag * x[k].real
            }
            x[i] = DSPComplex(real: v.real / gram[i * n + i].real, imag: v.imag / gram[i * n + i].real)
        }
        return true
    }

    /// Overlapping windows of a sound as frequencies, stored one frequency after another.
    private struct Frames {
        var values: [DSPComplex]
        let count: Int

        private static let shape: [Float] = (0..<window).map { (0.5 - 0.5 * cosf(2 * .pi * Float($0) / Float(window))).squareRoot() }

        init(_ sound: [Float], setup: FFTSetup) {
            let half = SpeakerEcho.window / 2, before = SpeakerEcho.window - hop
            count = (sound.count + before) / hop + 1
            values = [DSPComplex](repeating: DSPComplex(real: 0, imag: 0), count: half * count)
            var piece = [Float](repeating: 0, count: SpeakerEcho.window)
            var re = [Float](repeating: 0, count: half), im = re
            for t in 0..<count {
                let from = t * hop - before
                for i in 0..<SpeakerEcho.window {
                    let j = from + i
                    piece[i] = j >= 0 && j < sound.count ? sound[j] * Self.shape[i] : 0
                }
                re.withUnsafeMutableBufferPointer { r in im.withUnsafeMutableBufferPointer { i in
                    var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                    piece.withUnsafeBytes { vDSP_ctoz($0.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(half)) }
                    vDSP_fft_zrip(setup, &split, 1, 9, FFTDirection(FFT_FORWARD))
                } }
                for k in 0..<half { values[k * count + t] = DSPComplex(real: re[k], imag: im[k]) }
            }
        }

        func sound(length: Int, setup: FFTSetup) -> [Float] {
            let half = SpeakerEcho.window / 2, before = SpeakerEcho.window - hop
            var out = [Float](repeating: 0, count: length)
            var piece = [Float](repeating: 0, count: SpeakerEcho.window)
            var re = [Float](repeating: 0, count: half), im = re
            // The transform pair scales by 2N, and the squared windows add up to N / (2 · hop).
            let scale = Float(1) / Float(2 * SpeakerEcho.window) * Float(2 * hop) / Float(SpeakerEcho.window)
            for t in 0..<count {
                for k in 0..<half { let v = values[k * count + t]; re[k] = v.real; im[k] = v.imag }
                re.withUnsafeMutableBufferPointer { r in im.withUnsafeMutableBufferPointer { i in
                    var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                    vDSP_fft_zrip(setup, &split, 1, 9, FFTDirection(FFT_INVERSE))
                    piece.withUnsafeMutableBytes { vDSP_ztoc(&split, 1, $0.bindMemory(to: DSPComplex.self).baseAddress!, 2, vDSP_Length(half)) }
                } }
                let from = t * hop - before
                for i in 0..<SpeakerEcho.window {
                    let j = from + i
                    if j >= 0, j < length { out[j] += piece[i] * Self.shape[i] * scale }
                }
            }
            return out
        }
    }
}
