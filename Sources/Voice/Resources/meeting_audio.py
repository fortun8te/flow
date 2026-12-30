#!/usr/bin/env python3
"""Flow meeting audio helper: removes speaker echo from your mic and tells the voices on a call apart.

    meeting_audio.py clean TRACKS OUT          -> JSON {"echo": [[start, end, delay_ms], ...]}
    meeting_audio.py voices                    <- JSON on stdin, JSON on stdout
    meeting_audio.py enroll FILE...            -> JSON {"embedding": [...]}

Runs in its own environment (VOICE/Runtimes/meeting-audio, made by scripts/provision-meeting-audio.py) because the
notes worker uses plain Python. Local only. Never changes the recording: `clean` writes a second file.

Echo model, frame loop and the naming thresholds come from Anarlog (github.com/fastrepl/anarlog, MIT, Copyright (c)
2023-present Fastrepl, Inc.): crates/aec (DTLN-aec, 512 units) and crates/voiceprint/src/matching.rs.
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import wave
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import numpy as np

RATE = 16_000
MODELS = Path(os.environ.get("FLOW_MEETING_AUDIO_MODELS", Path(sys.prefix).parent / "models"))
BLOCK = 10 * RATE              # delay is tracked per 10 s: wireless speakers wobble by tens of ms
SECTION = 30 * BLOCK           # ... around one delay per 5 min, so swapping to headphones mid-call is noticed
LEAD, MAX_LAG = 1_600, 24_000  # the echo may arrive 0.1 s early to 1.5 s late (AirPlay was 0.9 s on 14 Dec)
MIN_ECHO = 15.0                # real calls scored 23 to 283; unrelated audio at most 6
ACTIVE = 1e-5                  # call power (-50 dBFS) that counts as somebody talking
MIN_SCORE, MIN_MARGIN = 0.62, 0.08   # Anarlog: name a voice only when it is clearly that person and nobody else
SAME_VOICE = 0.45              # average similarity that joins two stretches of one call into one voice
MIN_VOICE_SECONDS = 10.0


# ------------------------------------------------------------------------------------------------ echo

def correlation(mic, call):
    n = 1 << int(np.ceil(np.log2(len(mic) + MAX_LAG)))
    cross = np.fft.rfft(mic, n) * np.fft.rfft(call, n).conj()
    cross /= np.abs(cross) + 1e-9
    freq = np.fft.rfftfreq(n, 1 / RATE)
    cross[(freq < 200) | (freq > 4000)] = 0
    r = np.fft.irfft(cross, n)
    return np.concatenate([r[-LEAD:], r[:MAX_LAG]]) / (r.std() + 1e-12)


def find_echo(mic, call):
    """(score, delay per block in samples). A score under MIN_ECHO means the mic does not hear the call."""
    total, rows = np.zeros(LEAD + MAX_LAG), []
    for a in range(0, len(mic), BLOCK):
        x, y = mic[a:a + BLOCK], call[a:a + BLOCK]
        if len(x) < RATE or y.std() < 0.003 or x.std() < 1e-5:
            rows.append(None)
            continue
        r = correlation(x, y)
        rows.append(r)
        total += np.convolve(r ** 2, np.ones(80) / 80, "same")
    spread = np.median(np.abs(total - np.median(total))) * 1.4826
    if spread <= 0:
        return 0.0, []
    score = (total - np.median(total)) / spread
    best = last = int(np.argmax(score))
    lags = []
    for r in rows:
        if r is not None:
            low = max(0, best - 960)
            near = np.abs(r[low:best + 960])
            if near.max() > 6.5:
                last = low + int(np.argmax(near))
        lags.append(last - LEAD)
    return float(score[best]), lags


def align(call, lags, start):
    """The call as the mic heard it, for the section beginning at `start`."""
    out = np.zeros(min(SECTION, len(call) - start), "f")
    for i, lag in enumerate(lags):
        a, b = i * BLOCK, min((i + 1) * BLOCK, len(out))
        index = np.arange(a, b) + start - lag
        ok = (index >= 0) & (index < len(call))
        out[a:b][ok] = call[index[ok]]
    return out


class EchoModel:
    FRAME, HOP, UNITS = 512, 128, 512

    def __init__(self):
        import onnxruntime as ort
        opts = ort.SessionOptions()
        opts.intra_op_num_threads = opts.inter_op_num_threads = 1
        self.nets = [ort.InferenceSession(str(MODELS / f"model_512_{i}.onnx"), opts,
                                          providers=["CPUExecutionProvider"]) for i in (1, 2)]
        self.names = [[i.name for i in net.get_inputs()] for net in self.nets]

    def __call__(self, mic, call):
        n, pad = self.FRAME, self.FRAME - self.HOP
        x = np.concatenate([np.zeros(pad), mic, np.zeros(n + self.HOP)]).astype("f")
        y = np.concatenate([np.zeros(pad), call, np.zeros(n + self.HOP)]).astype("f")
        s1 = s2 = np.zeros((1, 2, self.UNITS, 2), "f")
        out = np.zeros(len(x), "f")
        for i in range(0, len(x) - n + 1, self.HOP):
            near, far = x[i:i + n], y[i:i + n]
            spec = np.fft.rfft(near)
            mask, s1 = self.nets[0].run(None, dict(zip(self.names[0], (
                np.abs(spec)[None, None].astype("f"), s1, np.abs(np.fft.rfft(far))[None, None].astype("f")))))
            guess = np.fft.irfft(spec * mask.ravel(), n).astype("f")[None, None]
            block, s2 = self.nets[1].run(None, dict(zip(self.names[1], (guess, s2, far[None, None]))))
            out[i:i + n] += block.ravel()
        return out[pad:pad + len(mic)]


def talking(call, hold=0.4):
    """0..1 per sample: is the other side audible? Held briefly on each side, with soft edges."""
    step = RATE // 50
    frames = len(call) // step + 1
    power = np.array([float(np.mean(call[i * step:(i + 1) * step] ** 2)) if len(call[i * step:(i + 1) * step]) else 0.0
                      for i in range(frames)])
    wide = 2 * int(hold * 50) + 1
    on = np.convolve(power > ACTIVE, np.ones(wide), "same") > 0
    return np.interp(np.arange(len(call)), (np.arange(frames) + 0.5) * step, on.astype(float)).astype("f")


def remove_echo(mic, call, model=None, workers=2):
    out, found, jobs = mic.copy(), [], []
    for start in range(0, len(mic), SECTION):
        part = mic[start:start + SECTION]
        score, lags = find_echo(part, call[start:start + SECTION])
        if score < MIN_ECHO:
            continue
        found.append([start / RATE, (start + len(part)) / RATE, round(float(np.median(lags)) * 1000 / RATE)])
        heard = align(call, lags, start)
        gate = talking(heard)
        warm = 2 * RATE
        for a in range(0, len(part), 6 * BLOCK):
            b = min(a + 6 * BLOCK, len(part))
            if gate[a:b].any():
                jobs.append((start, max(0, a - warm), a, b, part, heard, gate))
    if jobs:
        model = model or EchoModel()

        def run(job):
            start, w, a, b, part, heard, gate = job
            clean = model(part[w:b], heard[w:b])[a - w:]
            return start + a, start + b, gate[a:b] * clean + (1 - gate[a:b]) * part[a:b]
        with ThreadPoolExecutor(workers) as pool:
            for a, b, samples in pool.map(run, jobs):
                out[a:b] = samples
    return out, found


def read_tracks(path):
    with wave.open(str(path), "rb") as wav:
        if (wav.getnchannels(), wav.getframerate(), wav.getsampwidth()) != (2, RATE, 2):
            raise ValueError("expected Flow's 16 kHz stereo track file")
        data = np.frombuffer(wav.readframes(wav.getnframes()), "<i2").reshape(-1, 2)
    return data[:, 0].astype("f") / 32768, data[:, 1].astype("f") / 32768


def write_tracks(path, mic, call):
    data = np.stack([mic, call], 1)
    with wave.open(str(path), "wb") as wav:
        wav.setparams((2, 2, RATE, 0, "NONE", ""))
        wav.writeframes((np.clip(data, -1, 1) * 32767).round().astype("<i2").tobytes())


def clean(tracks, out):
    mic, call = read_tracks(tracks)
    cleaned, found = remove_echo(mic, call)
    if found:
        write_tracks(out, cleaned, call)
    return {"echo": found}


# ---------------------------------------------------------------------------------------------- voices

def unit(v):
    v = np.asarray(v, dtype=float)
    return v / (np.linalg.norm(v) + 1e-12)


class Fingerprint:
    def __init__(self):
        import sherpa_onnx
        self.net = sherpa_onnx.SpeakerEmbeddingExtractor(sherpa_onnx.SpeakerEmbeddingExtractorConfig(
            model=str(MODELS / "wespeaker_en_voxceleb_resnet34_LM.onnx"), num_threads=2))

    def __call__(self, samples):
        stream = self.net.create_stream()
        stream.accept_waveform(RATE, np.ascontiguousarray(samples, dtype="f"))
        stream.input_finished()
        return unit(self.net.compute(stream))


def cut(audio, seg, limit=10.0):
    a, b = seg["start"], min(seg["end"], len(audio) / RATE)
    if b - a > limit:                      # the middle of a long line is enough
        a, b = (a + b - limit) / 2, (a + b + limit) / 2
    return audio[int(a * RATE):int(b * RATE)]


def group(vectors, seconds):
    """Average-linkage clustering. Returns one group number per vector."""
    n = len(vectors)
    if not n:
        return []
    sim = np.stack(vectors) @ np.stack(vectors).T
    weight = np.ones(n)
    np.fill_diagonal(sim, -np.inf)
    owner = list(range(n))
    while True:
        i, j = np.unravel_index(int(np.argmax(sim)), sim.shape)
        if i == j or sim[i, j] < SAME_VOICE:
            break
        row = (sim[i] * weight[i] + sim[j] * weight[j]) / (weight[i] + weight[j])
        weight[i] += weight[j]
        sim[i], sim[:, i] = row, row
        sim[j], sim[:, j], sim[i, i] = -np.inf, -np.inf, -np.inf
        owner = [i if o == j else o for o in owner]
    return owner


def match_names(voices, known):
    """{voice id: name}. `known` is [(name, embedding)]. Both sides must be each other's clear best."""
    names = sorted({name for name, _ in known})
    ids = sorted(voices)
    if not names or not ids:
        return {}
    table = np.array([[max(float(unit(voices[i]) @ unit(e)) for n, e in known if n == name) for name in names]
                      for i in ids])

    def clear(row, k):
        rest = np.delete(row, k)
        return row[k] >= MIN_SCORE and (not len(rest) or row[k] - rest.max() >= MIN_MARGIN)
    result = {}
    for r, i in enumerate(ids):
        k = int(np.argmax(table[r]))
        if clear(table[r], k) and int(np.argmax(table[:, k])) == r and clear(table[:, k], r):
            result[i] = names[k]
    return result


def voices(request, fingerprint=None):
    """Labels each line. `drop` lists mic lines that are really the other person coming through the speakers."""
    fp = fingerprint or Fingerprint()
    mic, call = read_tracks(request["tracks"])
    cleaned = read_tracks(request["cleaned"])[0] if request.get("cleaned") else None
    segs = request["segments"]
    theirs = [i for i, s in enumerate(segs) if s["side"] == "call"]
    prints = {i: fp(cut(call, segs[i])) for i in theirs if segs[i]["end"] - segs[i]["start"] >= 0.8}
    length = {i: segs[i]["end"] - segs[i]["start"] for i in theirs}
    solid = [i for i in theirs if i in prints and length[i] >= 1.5]
    clusters = {}
    for i, g in zip(solid, group([prints[i] for i in solid], [length[i] for i in solid])):
        clusters.setdefault(g, []).append(i)
    big = [m for m in clusters.values() if sum(length[i] for i in m) >= MIN_VOICE_SECONDS]
    if not big and clusters:
        big = [max(clusters.values(), key=lambda m: sum(length[i] for i in m))]
    big.sort(key=min)                       # Speaker 1 is whoever spoke first
    centre = {str(k + 1): unit(sum(prints[i] * min(length[i], 10) for i in m)) for k, m in enumerate(big)}
    label = {i: str(k + 1) for k, m in enumerate(big) for i in m}
    for i in theirs:
        if i in label or not centre:
            continue
        if len(centre) == 1:
            label[i] = "1"
        elif i in prints:
            score, sid = max((float(prints[i] @ c), sid) for sid, c in centre.items())
            if score >= 0.3:
                label[i] = sid
    drop = []
    me = request.get("me")
    if me is not None and cleaned is not None and centre:
        me = unit(me)
        for i, s in enumerate(segs):
            if s["side"] != "mic" or s["end"] - s["start"] < 1.0:
                continue
            if not any(a <= s["start"] < b for a, b, _ in request.get("echo", [])):
                continue
            gate = talking(cut(call, dict(s, start=max(0, s["start"] - 1.5))))
            if gate.mean() < 0.3:
                continue

            def margin(audio):
                v = fp(cut(audio, s))
                return float(v @ me) - max(float(v @ c) for c in centre.values())
            if margin(mic) < -0.05 and margin(cleaned) < 0.05:
                drop.append(i)
    return {"drop": drop, "labels": {str(i): sid for i, sid in label.items()},
            "voices": {sid: {"embedding": [round(float(x), 5) for x in c],
                             "seconds": round(sum(length[i] for i, l in label.items() if l == sid), 1)}
                       for sid, c in centre.items()},
            "names": match_names(centre, [(k["name"], k["embedding"]) for k in request.get("known", [])])}


def enroll(paths):
    fp, parts = Fingerprint(), []
    for path in paths:
        raw = subprocess.run(["ffmpeg", "-v", "error", "-i", path, "-ac", "1", "-ar", str(RATE), "-f", "f32le", "-"],
                             capture_output=True, timeout=30).stdout
        x = np.frombuffer(raw, "f")
        if len(x) >= 4 * RATE and x.std() > 0.001:
            parts.append(fp(x[:15 * RATE]))
    if len(parts) < 3:
        return {"embedding": None}
    centre = unit(sum(parts))
    parts = [p for p in parts if float(p @ centre) >= 0.4] or parts   # leave out clips that are not the speaker
    return {"embedding": [round(float(x), 5) for x in unit(sum(parts))], "clips": len(parts)}


def main():
    cmd, args = sys.argv[1], sys.argv[2:]
    if cmd == "clean":
        result = clean(*args)
    elif cmd == "voices":
        result = voices(json.load(sys.stdin))
    elif cmd == "enroll":
        result = enroll(args)
    else:
        raise SystemExit("unknown command")
    print(json.dumps(result))


if __name__ == "__main__":
    main()
