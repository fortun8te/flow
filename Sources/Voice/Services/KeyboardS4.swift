import Foundation
import Accelerate
import CryptoKit

/// makes-sense/keyboard-36kb, larger/s4-balanced/model (Apache 2.0).
/// Score only spellings already proposed by Flow. Never generate arbitrary text.
struct KeyboardS4: Sendable {
    static let shared = KeyboardS4()
    private let weights: [String: [Float]]
    init?() {
        let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/VOICE/Models/KeyboardS4/model.safetensors")
        guard let data = try? Data(contentsOf: path), data.count == 14209784,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == "fbd579d2a113285ac23cd6d6eec2dabb01daef0ebb472f928cd3f4ee37ea203a",
              let header = try? JSONSerialization.jsonObject(with: data[8..<7928]) as? [String: Any] else { return nil }
        var result = [String: [Float]]()
        for (key, entry) in header {
            guard let offsets = (entry as? [String: Any])?["data_offsets"] as? [Int] else { continue }
            result[key] = data.subdata(in: (7928 + offsets[0])..<(7928 + offsets[1])).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }
        guard result.count == 74 else { return nil }
        weights = result
    }

    private func logits(_ ids: [Int]) -> [Float] {
        let n = ids.count
        let embed = weights["model.embed_tokens.weight"]!
        var x = ids.flatMap { embed[($0 * 192)..<($0 * 192 + 192)] }
        func project(_ a: [Float], _ b: [Float]) -> [Float] {
            let width = a.count / n, rows = b.count / width
            var y = [Float](repeating: 0, count: n * rows)
            cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, Int32(n), Int32(rows), Int32(width), 1, a, Int32(width), b, Int32(width), 0, &y, Int32(rows))
            return y
        }
        func norm(_ a: [Float], _ scale: [Float]) -> [Float] {
            var y = a
            for i in stride(from: 0, to: a.count, by: 192) {
                var sum: Float = 0
                for j in i..<i+192 { sum += a[j] * a[j] }
                let r = 1 / sqrt(sum / 192 + 1e-6)
                for j in 0..<192 { y[i+j] *= scale[j] * r }
            }
            return y
        }
        var cosines = [Float](), sines = [Float]()
        for i in ids.indices {
            for j in 0..<12 {
                let angle = Float(i) * pow(Float(100), -Float(j)/12)
                cosines.append(cos(angle))
                sines.append(sin(angle))
            }
        }
        func rotate(_ a: inout [Float]) {
            for i in ids.indices {
                for h in 0..<8 {
                    for j in 0..<12 {
                        let p = i*192+h*24+j, c = cosines[i*12+j], s = sines[i*12+j]
                        let v = a[p]
                        a[p] = v*c - a[p+12]*s
                        a[p+12] = v*s + a[p+12]*c
                    }
                }
            }
        }
        for layer in 0..<8 {
            func w(_ key: String) -> [Float] { weights["model.layers.\(layer).\(key).weight"]! }
            let a = norm(x, w("input_layernorm"))
            var q = project(a, w("self_attn.q_proj")), k = project(a, w("self_attn.k_proj"))
            rotate(&q)
            rotate(&k)
            let v = project(a, w("self_attn.v_proj"))
            var attention = [Float](repeating: 0, count: x.count)
            var scores = [Float](repeating: 0, count: n)
            for i in ids.indices {
                for h in 0..<8 {
                    let p = i*192+h*24
                    var peak = -Float.infinity
                    for j in 0...i {
                        let b = j*192+h*24
                        var dot: Float = 0
                        for z in 0..<24 { dot += q[p+z]*k[b+z] }
                        scores[j] = dot / sqrt(24)
                        peak = max(peak, scores[j])
                    }
                    var sum: Float = 0
                    for j in 0...i {
                        let b = j*192+h*24, factor = exp(scores[j]-peak)
                        sum += factor
                        for z in 0..<24 { attention[p+z] += factor*v[b+z] }
                    }
                    for z in 0..<24 { attention[p+z] /= sum }
                }
            }
            let o = project(attention, w("self_attn.o_proj"))
            for j in x.indices { x[j] += o[j] }
            let hidden = norm(x, w("post_attention_layernorm"))
            var gate = project(hidden, w("mlp.gate_proj"))
            let up = project(hidden, w("mlp.up_proj"))
            for j in gate.indices { gate[j] *= up[j] / (1 + exp(-gate[j])) }
            let down = project(gate, w("mlp.down_proj"))
            for j in x.indices { x[j] += down[j] }
        }
        return project(norm(x, weights["model.norm.weight"]!), embed)
    }

    func choice(context: String, candidates: [String]) -> String? {
        let alphabet = Array(" '.,?!-0abcdefghijklmnopqrstuvwxyz".utf8)
        func encode(_ s: String) -> [Int] {
            s.lowercased().utf8.map { byte in
                if (48...57).contains(byte) { return 16 }
                return alphabet.firstIndex(of: byte).map { $0 + 9 } ?? 8
            }
        }
        guard !candidates.isEmpty, candidates.allSatisfy({ (1...16).contains($0.utf8.count) }) else { return nil }
        var prefix = encode(context)
        let room = 61 - candidates.map { $0.utf8.count }.max()!
        if prefix.count < room { prefix.insert(1, at: 0) }
        else {
            prefix = Array(prefix.suffix(room))
            if let space = prefix.firstIndex(of: 9), space < prefix.count-1 { prefix.removeFirst(space+1) }
        }
        prefix.append(4)
        var scores = [Float]()
        for word in candidates {
            let answer = encode(word)
            let output = logits(prefix + answer)
            func logp(_ i: Int, _ token: Int) -> Float {
                let start = (prefix.count-1+i)*43
                let row = output[start..<start+43], peak = row.max()!
                return row[start+token] - peak - log(row.reduce(Float(0)) { $0 + exp($1-peak) })
            }
            if scores.isEmpty { scores.append(logp(0, 6)) }
            scores.append((answer+[2]).enumerated().reduce(Float(0)) { $0 + logp($1.offset, $1.element) })
        }
        guard let peak = scores.max(), let index = scores.firstIndex(of: peak), index > 0,
              scores.reduce(Float(0), { $0 + exp($1-peak) }) < 1.25 else { return nil }
        return candidates[index-1]
    }
}
