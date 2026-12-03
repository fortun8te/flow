#!/usr/bin/env python3
"""Score asrbench output against a manifest's reference text.

    score.py manifest.jsonl model-a.jsonl [model-b.jsonl ...]

Word error rate is edits / reference words after a light normalisation (case, punctuation,
number words, a few spelling pairs). The reference is whatever the manifest's "ref" holds.
When that is another recogniser's transcript and not a human one, read the number as
disagreement with that recogniser, and compare models with each other, not with zero.
Standard library only.
"""
import json
import re
import sys
import unicodedata

UNITS = {
    "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8,
    "nine": 9, "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15,
    "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19,
}
TENS = {"twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90}
SAME = {
    "ok": "okay", "alright": "all right", "gonna": "going to", "wanna": "want to", "gotta": "got to",
    "kinda": "kind of", "yeah": "yes", "yep": "yes", "yup": "yes", "cause": "because", "cuz": "because",
    "percent": "%", "dont": "don't", "cant": "can't", "im": "i'm", "ive": "i've",
}
FILLERS = {"um", "uh", "uhm", "erm", "hmm", "mm", "mhm", "ah", "eh"}


def normalise(text):
    text = unicodedata.normalize("NFKC", text).lower()
    text = text.replace("’", "'").replace("‘", "'").replace("%", " % ")
    text = re.sub(r"(?<=\d)[,](?=\d{3}\b)", "", text)          # 1,000 -> 1000
    text = re.sub(r"[^\w\s'%]", " ", text, flags=re.UNICODE)    # punctuation out, apostrophes stay
    words = []
    for word in text.split():
        word = word.strip("'")
        if not word or word in FILLERS:
            continue
        words.extend(SAME.get(word, word).split())
    out, i = [], 0
    while i < len(words):                                        # twenty five -> 25, five -> 5
        word = words[i]
        if word in TENS:
            value = TENS[word]
            if i + 1 < len(words) and words[i + 1] in UNITS and 0 < UNITS[words[i + 1]] < 10:
                value += UNITS[words[i + 1]]
                i += 1
            out.append(str(value))
        elif word in UNITS:
            out.append(str(UNITS[word]))
        else:
            out.append(word)
        i += 1
    return out


def edits(ref, hyp):
    previous = list(range(len(hyp) + 1))
    for i, r in enumerate(ref, 1):
        current = [i]
        for j, h in enumerate(hyp, 1):
            current.append(min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (r != h)))
        previous = current
    return previous[-1]


def quantile(values, q):
    values = sorted(values)
    return values[min(len(values) - 1, int(q * len(values)))] if values else 0.0


def load(path):
    with open(path, encoding="utf-8") as handle:
        return [json.loads(line) for line in handle if line.strip()]


def require_matching_ids(manifest, rows):
    reference_ids = {row["id"] for row in manifest}
    result_ids = {row["id"] for row in rows}
    if not reference_ids or len(reference_ids) != len(manifest) or len(result_ids) != len(rows):
        raise ValueError("empty manifest or duplicate clip IDs")
    if result_ids != reference_ids:
        missing = len(reference_ids - result_ids)
        extra = len(result_ids - reference_ids)
        raise ValueError(f"{missing} missing and {extra} unexpected clip IDs")


def score(manifest, rows):
    refs = {clip["id"]: clip for clip in manifest}
    total_edits = total_words = wrong_clips = empty = failed = scored = 0
    audio = decode = 0.0
    times = []
    buckets = {"<5s": [0, 0], "5-15s": [0, 0], ">15s": [0, 0]}
    for row in rows:
        clip = refs.get(row["id"])
        if clip is None:
            continue
        if row.get("error"):
            failed += 1
        ref, hyp = normalise(clip["ref"]), normalise(row.get("text") or "")
        if not ref:
            continue
        scored += 1
        if not hyp and not row.get("error"):
            empty += 1
        distance = edits(ref, hyp)
        total_edits += distance
        total_words += len(ref)
        wrong_clips += distance > 0
        seconds = row.get("seconds") or clip.get("dur") or 0
        bucket = buckets["<5s" if seconds < 5 else "5-15s" if seconds < 15 else ">15s"]
        bucket[0] += distance
        bucket[1] += len(ref)
        if not row.get("error") and row.get("ms", 0) > 0:
            audio += seconds
            decode += row["ms"] / 1000
            times.append(row["ms"])
    return {
        "clips": scored, "wer": 100 * total_edits / max(1, total_words),
        "clips_with_errors": 100 * wrong_clips / max(1, scored),
        "by_length": {k: round(100 * e / w, 2) if w else None for k, (e, w) in buckets.items()},
        "empty": empty, "failed": failed, "rtfx": audio / decode if decode else 0,
        "p50_ms": quantile(times, 0.5), "p90_ms": quantile(times, 0.9), "p99_ms": quantile(times, 0.99),
    }


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    manifest = load(sys.argv[1])
    print(f"{'model':28s} {'clips':>5s} {'WER%':>6s} {'clip-err%':>9s} {'<5s':>6s} {'5-15s':>6s} {'>15s':>6s} "
          f"{'RTFx':>6s} {'p50ms':>6s} {'p90ms':>6s} {'empty':>5s} {'fail':>5s}")
    for path in sys.argv[2:]:
        name = path.rsplit("/", 1)[-1].removesuffix(".jsonl")
        rows = load(path)
        try:
            require_matching_ids(manifest, rows)
        except ValueError as error:
            sys.exit(f"{name}: {error}")
        s = score(manifest, rows)
        b = s["by_length"]
        print(f"{name:28s} {s['clips']:5d} {s['wer']:6.2f} {s['clips_with_errors']:9.1f} "
              f"{b['<5s'] or 0:6.2f} {b['5-15s'] or 0:6.2f} {b['>15s'] or 0:6.2f} "
              f"{s['rtfx']:6.1f} {s['p50_ms']:6.0f} {s['p90_ms']:6.0f} {s['empty']:5d} {s['failed']:5d}")


if __name__ == "__main__":
    main()
