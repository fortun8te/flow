#!/usr/bin/env python3
"""Does a second recogniser's opinion on unsure words make the transcript better?

    second_opinion_sim.py manifest.jsonl primary.jsonl second.jsonl [second2.jsonl ...]

`primary.jsonl` is asrbench output that includes per-word confidence. Each `second` file is another
recogniser's output for the same clips (asrbench or whisper_batch.py). For every second recogniser the
script replays Flow's rule (`ShortClipSecondOpinion.swaps`): a word the primary was unsure of is
replaced when the second recogniser heard one different word in the same place. It then scores the
result against the manifest reference with score.py.

Prints counts only; no transcript text. Standard library only.
"""
import re
import sys

from score import edits, load, normalise, require_matching_ids

SHORT_SECONDS, SHORT_WORDS, SHORT_UNSURE, LONG_SECONDS, LONG_UNSURE = 4.0, 8, 0.95, 25.0, 0.6


def key(word):
    return "".join(c for c in word.lower().replace("’", "'") if c.isalnum() or c == "'")


def wanted(duration, words, long_seconds=LONG_SECONDS):
    if duration <= 0 or not words:
        return False
    if duration <= SHORT_SECONDS and len(words) <= SHORT_WORDS:
        return any(w["confidence"] < SHORT_UNSURE for w in words)
    return duration <= long_seconds and any(w["confidence"] < LONG_UNSURE for w in words)


def swaps(primary, second, long_unsure=LONG_UNSURE):
    """Port of ShortClipSecondOpinion.swaps."""
    p = [(key(w["word"]), w["confidence"]) for w in primary]
    p = [x for x in p if x[0]]
    w = [k for k in (key(t) for t in second.split()) if k]
    if not p or not w:
        return []
    unsure = SHORT_UNSURE if len(p) <= SHORT_WORDS else long_unsure
    n, m = len(p), len(w)
    lcs = [[0] * (m + 1) for _ in range(n + 1)]
    for i in range(n - 1, -1, -1):
        for j in range(m - 1, -1, -1):
            lcs[i][j] = lcs[i + 1][j + 1] + 1 if p[i][0] == w[j] else max(lcs[i + 1][j], lcs[i][j + 1])
    common = lcs[0][0]
    if not ((n == 1 and m == 1) or (common / max(n, m) >= (0.5 if n <= SHORT_WORDS else 0.6) and common >= 1)):
        return []
    out = []
    i = j = bi = bj = 0

    def close():
        if i - bi == 1 and j - bj == 1:
            a, b = p[bi], w[bj]
            inflection = (b.startswith(a[0]) or a[0].startswith(b)) and abs(len(a[0]) - len(b)) <= 3
            if a[1] < unsure and not inflection and 2 <= len(b) <= 12 and all(c.isalpha() or c == "'" for c in b):
                out.append((a[0], b))

    while i < n and j < m:
        if p[i][0] == w[j]:
            close(); i += 1; j += 1; bi, bj = i, j
        elif lcs[i + 1][j] >= lcs[i][j + 1]:
            i += 1
        else:
            j += 1
    i, j = n, m
    close()
    out = [pair for pair in out if sum(1 for x in p if x[0] == pair[0]) == 1]
    return out if len(out) <= (2 if n <= SHORT_WORDS else 3) else []


def apply(pairs, text):
    for heard, better in pairs:
        pattern = re.compile(r"(?i)(?<![^\W\d_'’])" + re.escape(heard) + r"(?![^\W\d_'’])")
        found = list(pattern.finditer(text))
        if len(found) != 1:
            continue
        original = found[0].group()
        replacement = better.capitalize() if original[:1].isupper() else better
        text = text[:found[0].start()] + replacement + text[found[0].end():]
    return text


def main():
    if len(sys.argv) < 4:
        sys.exit(__doc__)
    references = load(sys.argv[1])
    primary_rows = load(sys.argv[2])
    require_matching_ids(references, primary_rows)
    if not any(row.get("words") for row in primary_rows):
        sys.exit("primary results contain no word confidence scores")
    manifest = {clip["id"]: clip for clip in references}
    primary = {row["id"]: row for row in primary_rows}
    ids = list(manifest)

    def wer(texts):
        total = words = 0
        for i in ids:
            ref = normalise(manifest[i]["ref"])
            total += edits(ref, normalise(texts[i]))
            words += len(ref)
        return 100 * total / max(1, words)

    base = {i: primary[i].get("text") or "" for i in ids}
    print(f"{len(ids)} clips. Primary alone: {wer(base):.2f}%")
    print(f"{'second recogniser':26s} {'rule':30s} {'asked':>6s} {'changed':>8s} {'better':>7s} {'worse':>6s} {'WER%':>6s}")
    rules = {
        "default gate": dict(long_unsure=0.6, long_seconds=25.0, every=False),
        "long clips too (<=40 s)": dict(long_unsure=0.6, long_seconds=40.0, every=False),
        "every clip, unsure <0.60": dict(long_unsure=0.6, long_seconds=1e9, every=True),
        "every clip, unsure <0.80": dict(long_unsure=0.8, long_seconds=1e9, every=True),
    }
    for path in sys.argv[3:]:
        rows = load(path)
        require_matching_ids(references, rows)
        second = {row["id"]: row for row in rows}
        name = path.rsplit("/", 1)[-1].removesuffix(".jsonl")
        for label, rule in rules.items():
            texts, asked, changed, better, worse = {}, 0, 0, 0, 0
            for i in ids:
                words = primary[i].get("words") or []
                seconds = primary[i].get("seconds") or manifest[i].get("dur") or 0
                texts[i] = base[i]
                ask = i in second and (rule["every"] or wanted(seconds, words, rule["long_seconds"]))
                if not ask:
                    continue
                asked += 1
                pairs = swaps(words, second[i].get("text") or "", rule["long_unsure"])
                if not pairs:
                    continue
                texts[i] = apply(pairs, base[i])
                if texts[i] == base[i]:
                    continue
                changed += 1
                ref = normalise(manifest[i]["ref"])
                before, after = edits(ref, normalise(base[i])), edits(ref, normalise(texts[i]))
                better += after < before
                worse += after > before
            print(f"{name:26s} {label:30s} {asked:6d} {changed:8d} {better:7d} {worse:6d} {wer(texts):6.2f}")


if __name__ == "__main__":
    main()
