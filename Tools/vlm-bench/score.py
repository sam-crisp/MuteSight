#!/usr/bin/env python3
"""Score results/*.jsonl against the clip's labels and print a markdown table.

Usage: python3 score.py [--labels ../../Fixtures/IMG_2662.labels.json] [results/*.jsonl ...]
"program" matches label "content"; "ad" and "promo" both count as not-program, but only "ad" matches "ad".
Seconds before the warmup and within the tolerance of a segment boundary are skipped.
"""
import argparse
import json
import statistics
from pathlib import Path

HERE = Path(__file__).resolve().parent


def truth(t, labels):
    tol, warm = labels.get("tolerance", 2.5), labels.get("warmup", 8)
    if t < warm:
        return None
    segs = labels["segments"]
    if any(abs(t - s["start"]) <= tol for s in segs[1:]):
        return None
    for s in segs:
        if s["start"] <= t < s["end"]:
            return "program" if s["label"] == "content" else s["label"]
    return None


def pct(n, d):
    return f"{100 * n / d:.0f}% ({n}/{d})" if d else "-"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--labels", default=str(HERE.parents[1] / "Fixtures" / "IMG_2662.labels.json"))
    ap.add_argument("files", nargs="*")
    args = ap.parse_args()
    labels = json.load(open(args.labels))
    files = [Path(f) for f in args.files] or sorted((HERE / "results").glob("*.jsonl"))

    print("| Run | Accuracy | Program | Ad | Unparsed | Median s/query | p95 s/query | Peak GB |")
    print("|---|---|---|---|---|---|---|---|")
    for f in files:
        rows = [json.loads(line) for line in open(f)]
        ok = n = okp = np_ = oka = na = unparsed = 0
        for r in rows:
            want = truth(r["t"], labels)
            if want is None:
                continue
            n += 1
            unparsed += r["label"] is None
            hit = r["label"] == want
            ok += hit
            if want == "program":
                np_ += 1
                okp += hit
            else:
                na += 1
                oka += hit
        secs = sorted(r["seconds"] for r in rows[1:]) or [0]  # first query includes warm-up
        p95 = secs[min(len(secs) - 1, int(len(secs) * 0.95))]
        peak = max((r.get("peak_gb") or 0) for r in rows)
        print(f"| {f.stem} | {pct(ok, n)} | {pct(okp, np_)} | {pct(oka, na)} | {unparsed} | "
              f"{statistics.median(secs):.2f} | {p95:.2f} | {peak:.1f} |")


if __name__ == "__main__":
    main()
