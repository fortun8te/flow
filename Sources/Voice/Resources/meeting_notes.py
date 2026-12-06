#!/usr/bin/env python3
"""Flow meeting notes worker: turns a saved meeting recording into a speaker-split transcript and short notes.

    meeting_notes.py enqueue --id ID --audio WAV [--tracks WAV] [--calendar-title T] [--source APP]
    meeting_notes.py drain                 process every job that is due (what the LaunchAgent runs)
    meeting_notes.py process ID [--asr auto|pc|mac] [--llm auto|pc|mac|none]
    meeting_notes.py status [ID]

Everything stays on the user's machines:
  * Words: Parakeet Ultra on the PC when it is already awake (never woken, the PC hold flag
    respected, see the local ASR helper), otherwise on this Mac. A failed PC run falls back to the Mac.
  * Speakers: Flow records a second file, tracks-*.wav, with the microphone on the left and the call's sound on the
    right. Left = "You", right = "Others". Words the mic only heard through the speakers are dropped.
  * Notes: the PURE gateway on 127.0.0.1:18893 only when the PC answers ssh and no chat is using it, else a local
    llama-server with Qwen3.5 9B on this Mac. Never a cloud model.
  * Audio is never deleted. A job that fails stays queued and is retried with back-off; nothing is lost.
"""
from __future__ import annotations

import argparse
import fcntl
import json
import os
import re
import shutil
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import urllib.request
import uuid
from datetime import datetime, timezone
from pathlib import Path

HOME = Path.home()
VOICE = Path(os.environ.get("FLOW_VOICE_DIR", HOME / "Library/Application Support/VOICE"))
JOBS = Path(os.environ.get("FLOW_MEETING_JOBS", VOICE / "meeting-jobs"))
DB = Path(os.environ.get("FLOW_VOICE_DB", VOICE / "voice.db"))
LOG = Path(os.environ.get("FLOW_MEETING_LOG", HOME / "Library/Logs/flow-meeting-notes.log"))
WATCH = Path(os.environ.get("FLOW_ULTRAASR_DIR", HOME / ".agents/skills/watch/scripts"))
RUNTIME = VOICE / "Runtimes/llama-prism-b12128/llama-server"
MAC_LLM = VOICE / "Models/PolishReview/Qwen3.5-9B-Q4_K_M.gguf"
GATEWAY = os.environ.get("FLOW_NOTES_GATEWAY", "http://127.0.0.1:18893")
PC_DEFAULT_MODEL = "Inkling-2-Mini-UD-Q2_K_XL"
PC_QWEN_MODEL = "qwen3.8-flash-next-iq3xxs"
MAX_ATTEMPTS = 12
CHUNK_CHARS = 36_000          # transcript characters per notes pass (fits a 32K context with room to answer)

ME, OTHERS, MEETING = "You", "Others", "Meeting"


# ------------------------------------------------------------------------------------------- small helpers

def log(text: str) -> None:
    line = f"{datetime.now().strftime('%Y-%m-%d %H:%M:%S')} {text}"
    print(line, file=sys.stderr, flush=True)
    try:
        LOG.parent.mkdir(parents=True, exist_ok=True)
        with LOG.open("a") as f:
            f.write(line + "\n")
    except OSError:
        pass


def ffmpeg() -> str:
    return shutil.which("ffmpeg") or "/opt/homebrew/bin/ffmpeg"


def now_iso() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def job_path(mid: str) -> Path:
    return JOBS / f"{mid}.json"


def load_job(mid: str) -> dict | None:
    try:
        return json.loads(job_path(mid).read_text())
    except (OSError, ValueError):
        return None


def save_job(job: dict) -> None:
    JOBS.mkdir(parents=True, exist_ok=True)
    job["updatedAt"] = now_iso()
    tmp = job_path(job["id"]).with_suffix(".tmp")
    tmp.write_text(json.dumps(job, indent=1))
    os.replace(tmp, job_path(job["id"]))


def set_state(job: dict, state: str, line: str, **extra) -> None:
    """`line` is the one plain sentence PURE shows on the meeting while it waits."""
    job.update(state=state, line=line, **extra)
    save_job(job)
    log(f"{job['id'][:8]} {state}: {line}")


def import_router():
    sys.path.insert(0, str(WATCH))
    import ultraasr  # noqa: E402  (lives in the shared watch skill)
    return ultraasr


# ------------------------------------------------------------------------------------------- audio

def channel_peak_db(path: Path, channel: int | None) -> float:
    """Loudest sample of one channel in dBFS (-inf for silence)."""
    af = f"pan=mono|c0=c{channel}," if channel is not None else ""
    cp = subprocess.run([ffmpeg(), "-hide_banner", "-nostats", "-i", str(path), "-af", af + "volumedetect",
                         "-f", "null", "-"], capture_output=True, text=True, timeout=600)
    m = re.search(r"max_volume:\s*(-?[\d.]+|-inf) dB", cp.stderr)
    if not m or m.group(1) == "-inf":
        return float("-inf")
    return float(m.group(1))


def split_tracks(tracks: Path, folder: Path) -> dict[str, Path]:
    """Left = the microphone, right = the call. A side that never rises above -50 dBFS is left out."""
    out = {}
    for ch, who in ((0, "mic"), (1, "call")):
        if channel_peak_db(tracks, ch) < -50:
            log(f"{tracks.name}: {who} side is silent, skipped")
            continue
        dest = folder / f"{who}.wav"
        cp = subprocess.run([ffmpeg(), "-hide_banner", "-loglevel", "error", "-y", "-i", str(tracks),
                             "-af", f"pan=mono|c0=c{ch}", "-ar", "16000", "-c:a", "pcm_s16le", str(dest)],
                            capture_output=True, text=True, timeout=600)
        if cp.returncode == 0 and dest.exists():
            out[who] = dest
    return out


def tracks_for(audio: Path) -> Path | None:
    """Flow writes Audio/tracks-<stamp>-<id>.wav next to Audio/meeting-<stamp>-<id>.wav."""
    if not audio.name.startswith("meeting-"):
        return None
    candidate = audio.with_name("tracks-" + audio.name[len("meeting-"):])
    return candidate if candidate.exists() and candidate.stat().st_size > 4096 else None


# ------------------------------------------------------------------------------------------- words

def words(text: str) -> list[str]:
    return re.findall(r"[a-z0-9']+", text.lower())


def drop_bleed(mine: list[dict], theirs: list[dict], window: float = 1.5, share: float = 0.6) -> list[dict]:
    """Mic segments that mostly repeat what the call said at the same moment came through the speakers: drop them."""
    kept = []
    for seg in mine:
        ws = words(seg["text"])
        if not ws:
            continue
        near = set()
        for other in theirs:
            if other["end"] >= seg["start"] - window and other["start"] <= seg["end"] + window:
                near.update(words(other["text"]))
        heard = sum(1 for w in ws if w in near) / len(ws)
        if near and heard >= share:
            continue
        kept.append(seg)
    return kept


def clean(text: str) -> str:
    return re.sub(r"^[\s.,;:]+", "", text).strip()


class Transcriber:
    """One warm Parakeet Ultra session: the PC when it is awake, otherwise this Mac. Falls back once."""

    def __init__(self, prefer: str = "auto"):
        self.asr = import_router()
        self.prefer = prefer
        self.session = None
        self.where = None

    def _open(self, where: str):
        a = self.asr
        if where == "pc":
            p = a.pc_state()
            if not p.get("ok"):
                raise RuntimeError(p.get("why") or "PC not available")
            route = a.Route("pc", "cuda" if p.get("card_free") else "cpu",
                            "PC awake" + ("" if p.get("card_free") else f"; {p.get('why')}, on its processor"))
        else:
            m = a.mac_state()
            if not m.get("ok"):
                raise RuntimeError(m.get("why"))
            route = a.Route("mac", why="this Mac")
        self.session = a.open_session(route)
        self.where = route.label
        log(f"transcribing with {route.label} ({route.why})")

    def start(self, on_where=None):
        order = {"pc": ["pc"], "mac": ["mac"]}.get(self.prefer, ["pc", "mac"])
        errors = []
        for where in order:
            try:
                if on_where:
                    on_where(where)
                self._open(where)
                return
            except Exception as exc:  # noqa: BLE001
                errors.append(f"{where}: {exc}")
                log(f"{where} unavailable: {exc}")
        raise RuntimeError("; ".join(errors) or "no Parakeet route")

    def transcribe(self, path: Path) -> list[dict]:
        try:
            result = self.session.transcribe(path)
        except Exception as exc:  # noqa: BLE001
            if self.session.where == "pc" and self.prefer != "pc":
                log(f"PC run failed ({exc}); moving to the Mac")
                self.close()
                self._open("mac")
                result = self.session.transcribe(path)
            else:
                raise
        return [{"start": float(s.get("start") or 0), "end": float(s.get("end") or 0), "text": clean(str(s["text"]))}
                for s in result.get("segments") or [] if clean(str(s.get("text") or ""))]

    def close(self):
        if self.session:
            try:
                self.session.close()
            finally:
                self.session = None


def build_transcript(audio: Path, tracks: Path | None, transcriber: Transcriber) -> tuple[list[dict], bool]:
    """Returns (segments, split) where each segment has speaker/start/end/text, sorted by time."""
    folder = Path(tempfile.mkdtemp(prefix="flow-meeting-"))
    try:
        sides = split_tracks(tracks, folder) if tracks else {}
        if sides:
            mine = transcriber.transcribe(sides["mic"]) if "mic" in sides else []
            theirs = transcriber.transcribe(sides["call"]) if "call" in sides else []
            before = len(mine)
            mine = drop_bleed(mine, theirs)
            if before != len(mine):
                log(f"dropped {before - len(mine)} mic segment(s) that were the call coming through the speakers")
            segs = [dict(s, speaker=ME) for s in mine] + [dict(s, speaker=OTHERS) for s in theirs]
            split = bool(mine) and bool(theirs)
        else:
            segs = [dict(s, speaker=MEETING) for s in transcriber.transcribe(audio)]
            split = False
        segs.sort(key=lambda s: (s["start"], 0 if s["speaker"] == ME else 1))
        return segs, split
    finally:
        shutil.rmtree(folder, ignore_errors=True)


# ------------------------------------------------------------------------------------------- database

def db() -> sqlite3.Connection:
    con = sqlite3.connect(str(DB), timeout=30)
    con.execute("PRAGMA busy_timeout = 30000")
    return con


def meeting_row(mid: str) -> dict | None:
    with db() as con:
        con.row_factory = sqlite3.Row
        row = con.execute("SELECT id, title, date, duration, audioFilePath, pinnedNote, sourceApp FROM meetings WHERE id = ?",
                          (mid,)).fetchone()
        return dict(row) if row else None


def write_segments(mid: str, segs: list[dict]) -> None:
    con = db()
    try:
        con.execute("BEGIN IMMEDIATE")
        con.execute("DELETE FROM segments WHERE meetingId = ?", (mid,))
        con.executemany(
            "INSERT INTO segments (id, meetingId, speaker, text, startTime, endTime, confidence, speakerId, isFinal) "
            "VALUES (?, ?, ?, ?, ?, ?, NULL, NULL, 1)",
            [(str(uuid.uuid4()).upper(), mid, s["speaker"], s["text"], s["start"], s["end"]) for s in segs])
        if segs:
            con.execute("UPDATE meetings SET duration = MAX(duration, ?) WHERE id = ?", (segs[-1]["end"], mid))
        con.commit()
    except Exception:
        con.rollback()
        raise
    finally:
        con.close()


GENERIC = [re.compile(p, re.I) for p in (
    r"^untitled( meeting)?$", r"^meeting [a-z]{3} \d{1,2}, \d{1,2}:\d{2}( [ap]m)?$",
    r"^(morning|afternoon|evening|night|late night)\b.*\b(recording|solo recording)\b",
    r"^(morning|afternoon|evening|night) recording", r"^(new )?(meeting|recording)( \d+)?$",
    r"^recording\s+[—-]", r"\bmeet with\b|\bcall with\b|\bsolo recording\b")]


def generic_title(title: str | None) -> bool:
    t = (title or "").strip()
    return not t or any(p.search(t) for p in GENERIC)


def write_notes(mid: str, notes: dict, title: str | None) -> None:
    overview = "\n".join("- " + n for n in notes.get("notes") or [])
    items = [{"id": str(uuid.uuid4()).upper(), "text": a["text"], "assignee": a.get("owner") or None,
              "dueDate": None, "isCompleted": False} for a in notes.get("action_items") or []]
    con = db()
    try:
        con.execute("BEGIN IMMEDIATE")
        con.execute("DELETE FROM summaries WHERE meetingId = ?", (mid,))
        con.execute("INSERT INTO summaries (id, meetingId, overview, keyDecisionsJson, actionItemsJson, openQuestionsJson) "
                    "VALUES (?, ?, ?, ?, ?, ?)",
                    (str(uuid.uuid4()).upper(), mid, overview, json.dumps(notes.get("decisions") or []),
                     json.dumps(items), json.dumps(notes.get("open_questions") or [])))
        if title:
            con.execute("UPDATE meetings SET title = ? WHERE id = ?", (title, mid))
        con.commit()
    except Exception:
        con.rollback()
        raise
    finally:
        con.close()


# ------------------------------------------------------------------------------------------- notes (local models only)

SYSTEM = (
    "You write meeting notes for the user, like Granola: short, specific, plain English, no filler, no em dashes. "
    "'You' in the transcript is the user. 'Others' is everyone else on the call. Never invent facts that are not in "
    "the transcript. Answer with JSON only.")

SHAPE = (
    '{"title": "3 to 6 word title naming what the meeting was about", '
    '"notes": ["5 to 10 short bullet notes, most important first, with names, numbers and dates kept"], '
    '"decisions": ["what was decided, if anything"], '
    '"action_items": [{"owner": "You or a name, or empty", "text": "the concrete next step, with its deadline if said"}]}')


def stamp(seconds: float) -> str:
    s = int(max(0, seconds))
    return f"{s // 3600}:{s % 3600 // 60:02d}:{s % 60:02d}" if s >= 3600 else f"{s // 60}:{s % 60:02d}"


def transcript_text(segs: list[dict]) -> str:
    lines, last = [], None
    for s in segs:
        if s["speaker"] == last and lines:
            lines[-1] += " " + s["text"]
        else:
            lines.append(f"[{stamp(s['start'])}] {s['speaker']}: {s['text']}")
            last = s["speaker"]
    return "\n".join(lines)


def notes_prompt(transcript: str, user_notes: str, calendar_title: str | None, partial: bool) -> str:
    parts = []
    if calendar_title:
        parts.append(f"Calendar event: {calendar_title}")
    if user_notes.strip():
        parts.append("The user typed these notes during the meeting. Build the notes around them: keep every one of their "
                     "points in their order, fill each in with the specifics from the transcript, then add anything "
                     "important they missed.\n<user_notes>\n" + user_notes.strip() + "\n</user_notes>")
    parts.append(("This is one part of a longer meeting.\n" if partial else "") +
                 "<transcript>\n" + transcript + "\n</transcript>")
    parts.append("Return exactly this JSON shape:\n" + SHAPE)
    return "\n\n".join(parts)


def parse_json(text: str) -> dict:
    text = re.sub(r"<think>.*?</think>", "", text, flags=re.S).strip()
    m = re.search(r"\{.*\}", text, flags=re.S)
    if not m:
        raise ValueError("model answered without JSON")
    data = json.loads(m.group(0))
    out = {"title": str(data.get("title") or "").strip().strip('"')[:80],
           "notes": [str(x).strip() for x in data.get("notes") or [] if str(x).strip()],
           "decisions": [str(x).strip() for x in data.get("decisions") or [] if str(x).strip()],
           "action_items": []}
    for a in data.get("action_items") or []:
        if isinstance(a, dict) and str(a.get("text") or "").strip():
            out["action_items"].append({"owner": str(a.get("owner") or "").strip(), "text": str(a["text"]).strip()})
        elif isinstance(a, str) and a.strip():
            out["action_items"].append({"owner": "", "text": a.strip()})
    return out


def chat(url: str, model: str, prompt: str, timeout: float, extra: dict | None = None) -> str:
    body = {"model": model, "temperature": 0.2, "max_tokens": 1800, "stream": False,
            "messages": [{"role": "system", "content": SYSTEM}, {"role": "user", "content": prompt}]}
    body.update(extra or {})
    req = urllib.request.Request(url + "/v1/chat/completions", data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json", "X-Client": "flow-meeting-notes"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        data = json.load(r)
    return data["choices"][0]["message"].get("content") or ""


class PCNotes:
    label = "PC"

    def __init__(self):
        asr = import_router()
        awake, why = asr.pc_reachable()      # plain ssh, never a wake packet
        if not awake:
            raise RuntimeError(why)
        status = asr.gateway_status()
        if status is None:
            raise RuntimeError("PURE gateway not running")
        busy = asr.chat_busy(status)
        if busy:
            raise RuntimeError(busy)
        loaded = str(status.get("loaded") or status.get("loaded_model") or "").lower()
        self.model = PC_QWEN_MODEL if "qwen" in loaded else PC_DEFAULT_MODEL

    def ask(self, prompt: str) -> str:
        return chat(GATEWAY, self.model, prompt, timeout=600)

    def close(self):
        pass


class MacNotes:
    label = "this Mac"

    def __init__(self):
        if not (RUNTIME.exists() and MAC_LLM.exists()):
            raise RuntimeError("local notes model missing")
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            self.port = s.getsockname()[1]
        self.url = f"http://127.0.0.1:{self.port}"
        env = dict(os.environ, DYLD_LIBRARY_PATH=str(RUNTIME.parent))
        self.proc = subprocess.Popen([str(RUNTIME), "-m", str(MAC_LLM), "--host", "127.0.0.1", "--port", str(self.port),
                                      "-c", "32768", "-ngl", "99", "--jinja", "--no-webui", "-np", "1"],
                                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env)
        deadline = time.time() + 180
        while time.time() < deadline:
            if self.proc.poll() is not None:
                raise RuntimeError("local notes model did not start")
            try:
                with urllib.request.urlopen(self.url + "/health", timeout=2) as r:
                    if r.status == 200:
                        return
            except Exception:  # noqa: BLE001
                time.sleep(1)
        self.close()
        raise RuntimeError("local notes model took too long to start")

    def ask(self, prompt: str) -> str:
        return chat(self.url, "local", prompt, timeout=900,
                    extra={"chat_template_kwargs": {"enable_thinking": False}, "response_format": {"type": "json_object"}})

    def close(self):
        if getattr(self, "proc", None) and self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=15)
            except subprocess.TimeoutExpired:
                self.proc.kill()


def open_notes_model(prefer: str):
    order = {"pc": [PCNotes], "mac": [MacNotes]}.get(prefer, [PCNotes, MacNotes])
    errors = []
    for kind in order:
        try:
            return kind()
        except Exception as exc:  # noqa: BLE001
            errors.append(f"{kind.label}: {exc}")
            log(f"notes on {kind.label} unavailable: {exc}")
    raise RuntimeError("; ".join(errors))


def make_notes(segs: list[dict], user_notes: str, calendar_title: str | None, prefer: str) -> tuple[dict, str]:
    text = transcript_text(segs)
    chunks, cur = [], []
    for line in text.split("\n"):
        if cur and sum(len(x) + 1 for x in cur) + len(line) > CHUNK_CHARS:
            chunks.append("\n".join(cur))
            cur = []
        cur.append(line)
    if cur:
        chunks.append("\n".join(cur))
    model = open_notes_model(prefer)
    try:
        if len(chunks) == 1:
            return parse_json(model.ask(notes_prompt(chunks[0], user_notes, calendar_title, False))), model.label
        parts = [parse_json(model.ask(notes_prompt(c, "", calendar_title, True))) for c in chunks]
        merged = "\n".join("- " + n for p in parts for n in p["notes"] + p["decisions"]) + "\n" + "\n".join(
            f"- TODO {a['owner']}: {a['text']}" for p in parts for a in p["action_items"])
        return parse_json(model.ask(notes_prompt("Notes from each part of the meeting, in order:\n" + merged,
                                                 user_notes, calendar_title, False))), model.label
    finally:
        model.close()


# ------------------------------------------------------------------------------------------- jobs

def enqueue(args) -> int:
    JOBS.mkdir(parents=True, exist_ok=True)
    job = load_job(args.id) or {"id": args.id, "attempts": 0, "createdAt": now_iso()}
    job.update(audio=args.audio, tracks=args.tracks or None, calendarTitle=args.calendar_title or None,
               sourceApp=args.source or None, state="queued", line="Waiting to transcribe", nextTry=0, error=None)
    save_job(job)
    log(f"{args.id[:8]} queued ({Path(args.audio).name}{', two tracks' if args.tracks else ''})")
    return 0


def process(mid: str, asr: str = "auto", llm: str = "auto") -> bool:
    job = load_job(mid)
    if not job:
        log(f"{mid[:8]}: no job")
        return False
    row = meeting_row(mid)
    if row is None:
        raise RuntimeError("meeting is not in the archive yet")
    audio = Path(job.get("audio") or row.get("audioFilePath") or "")
    if not audio.exists():
        raise RuntimeError(f"audio file missing: {audio}")
    tracks = Path(job["tracks"]) if job.get("tracks") and Path(job["tracks"]).exists() else tracks_for(audio)

    if not job.get("transcribed"):
        tr = Transcriber(asr)

        def say_where(where):
            set_state(job, "transcribing", "Transcribing on the PC" if where == "pc" else "Transcribing on this Mac")
        tr.start(say_where)
        try:
            set_state(job, "transcribing", "Transcribing on the PC" if (tr.where or "").find("pc") >= 0
                      else "Transcribing on this Mac", where=tr.where)
            segs, split = build_transcript(audio, tracks, tr)
        finally:
            tr.close()
        write_segments(mid, segs)
        job.update(transcribed=True, segments=len(segs), split=split)
        save_job(job)
        log(f"{mid[:8]} transcript saved: {len(segs)} segments, {'You/Others' if split else 'one voice'}, {tr.where}")
    else:
        with db() as con:
            segs = [{"speaker": r[0], "text": r[1], "start": r[2], "end": r[3]} for r in con.execute(
                "SELECT speaker, text, startTime, endTime FROM segments WHERE meetingId = ? ORDER BY startTime", (mid,))]

    spoken = sum(len(words(s["text"])) for s in segs)
    if llm == "none" or spoken < 25:
        set_state(job, "done", "Done" if spoken else "No speech found", notes=False)
        return True
    set_state(job, "notes", "Writing notes")
    row = meeting_row(mid) or row
    notes, where = make_notes(segs, row.get("pinnedNote") or "", job.get("calendarTitle"), llm)
    title = None
    if generic_title(row.get("title")):
        title = job.get("calendarTitle") or notes.get("title") or None
    write_notes(mid, notes, title)
    set_state(job, "done", "Done", notes=True, notesBy=where)
    log(f"{mid[:8]} notes saved by {where}: {len(notes['notes'])} notes, {len(notes['action_items'])} action items")
    return True


def backoff_minutes(attempts: int) -> int:
    return min(5 * 2 ** max(0, attempts - 1), 120)


def drain(args) -> int:
    JOBS.mkdir(parents=True, exist_ok=True)
    lock = open(JOBS / ".lock", "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        log("another drain is running")
        return 0
    rc = 0
    for path in sorted(JOBS.glob("*.json"), key=lambda p: p.stat().st_mtime):
        job = load_job(path.stem)
        if not job or job.get("state") in ("done", "stuck"):
            continue
        if float(job.get("nextTry") or 0) > time.time():
            continue
        try:
            process(job["id"], args.asr, args.llm)
        except Exception as exc:  # noqa: BLE001
            job = load_job(path.stem) or job
            attempts = int(job.get("attempts") or 0) + 1
            wait = backoff_minutes(attempts)
            when = datetime.fromtimestamp(time.time() + wait * 60).strftime("%H:%M")
            if attempts >= MAX_ATTEMPTS:
                set_state(job, "stuck", "Couldn't transcribe yet. The audio is kept.", attempts=attempts, error=str(exc)[:400])
            else:
                set_state(job, "retry", f"Waiting for the PC or Mac, trying again at {when}", attempts=attempts,
                          nextTry=time.time() + wait * 60, error=str(exc)[:400])
            rc = 1
    return rc


def status(args) -> int:
    paths = [job_path(args.id)] if args.id else sorted(JOBS.glob("*.json"))
    for p in paths:
        job = load_job(p.stem)
        if job:
            print(f"{job['id'][:8]}  {job.get('state'):<12} {job.get('line') or ''}  {job.get('where') or ''}")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description="Flow meeting notes worker")
    sub = ap.add_subparsers(dest="cmd", required=True)
    e = sub.add_parser("enqueue")
    e.add_argument("--id", required=True)
    e.add_argument("--audio", required=True)
    e.add_argument("--tracks")
    e.add_argument("--calendar-title")
    e.add_argument("--source")
    for name in ("drain", "process"):
        p = sub.add_parser(name)
        if name == "process":
            p.add_argument("id")
        p.add_argument("--asr", default=os.environ.get("FLOW_MEETING_ASR", "auto"), choices=["auto", "pc", "mac"])
        p.add_argument("--llm", default=os.environ.get("FLOW_MEETING_LLM", "auto"), choices=["auto", "pc", "mac", "none"])
    s = sub.add_parser("status")
    s.add_argument("id", nargs="?")
    a = ap.parse_args()
    if a.cmd == "enqueue":
        return enqueue(a)
    if a.cmd == "drain":
        return drain(a)
    if a.cmd == "status":
        return status(a)
    return 0 if process(a.id, a.asr, a.llm) else 1


if __name__ == "__main__":
    raise SystemExit(main())
