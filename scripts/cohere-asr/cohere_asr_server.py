#!/usr/bin/env python3
"""Cohere Transcribe 2 (MLX) for Flow dictation, kept warm on 127.0.0.1.

    cohere_asr_server.py MODEL_DIR PORT

GET  /health      200 {"ready": true} once the model is loaded.
POST /transcribe  body = 16 kHz mono float32 little-endian PCM.
                  200 {"text", "words": [[word, start, end], ...], "ms", "runaway"}

stdin is Flow's lifeline: when it closes (Flow quit or crashed) the server exits.
Output is capped at 24 + 8 tokens per second of audio, and a decode that repeats one
phrase over and over is flagged "runaway" so Flow falls back to its own recognizer
"""
import json
import os
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import numpy as np

MODEL_DIR, PORT = sys.argv[1], int(sys.argv[2])
SAMPLE_RATE = 16_000
state = {"model": None}
decode_lock = threading.Lock()


def lifeline():
    try:
        while sys.stdin.buffer.read(4096):
            pass
    finally:
        os._exit(0)


def runaway(words):
    """True when one 1-4 word phrase repeats six or more times in a row."""
    low = [w.lower().strip(".,!?;:") for w in words]
    for size in range(1, 5):
        run, i = 1, size
        while i + size <= len(low):
            if low[i:i + size] == low[i - size:i]:
                run += 1
                if run >= 6:
                    return True
                i += size
            else:
                run, i = 1, i + 1
    return False


def transcribe(samples):
    seconds = len(samples) / SAMPLE_RATE
    started = time.perf_counter()
    with decode_lock:
        out = state["model"].generate(samples, sample_rate=SAMPLE_RATE, language="en",
                                      transcript_mode="verbatim", word_timestamps=True,
                                      max_tokens=int(24 + 8 * seconds))
    words = []
    for segment in out.segments or []:
        for w in segment.get("words") or []:
            words.append([w["word"], round(float(w["start"]), 3), round(float(w["end"]), 3)])
    text = (out.text or "").strip()
    return {"text": text, "words": words, "ms": round((time.perf_counter() - started) * 1000, 1),
            "runaway": runaway(text.split())}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, code, body):
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == "/health":
            self.reply(200 if state["model"] else 503, {"ready": state["model"] is not None})
        else:
            self.reply(404, {})

    def do_POST(self):
        if self.path != "/transcribe" or state["model"] is None:
            self.reply(503, {"error": "not ready"})
            return
        length = int(self.headers.get("Content-Length") or 0)
        samples = np.frombuffer(self.rfile.read(length), dtype="<f4").copy()
        if samples.size == 0:
            self.reply(200, {"text": "", "words": [], "ms": 0, "runaway": False})
            return
        try:
            self.reply(200, transcribe(samples))
        except Exception as error:  # Flow falls back to its own recognizer
            self.reply(500, {"error": repr(error)})


def main():
    threading.Thread(target=lifeline, daemon=True).start()
    server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    from mlx_audio.stt import load
    model = load(MODEL_DIR)
    model.generate(np.zeros(SAMPLE_RATE, dtype=np.float32), sample_rate=SAMPLE_RATE, language="en",
                   max_tokens=8)  # compile once so the first dictation is warm
    state["model"] = model
    threading.Event().wait()


if __name__ == "__main__":
    main()
