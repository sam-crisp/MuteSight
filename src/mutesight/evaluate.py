"""Score a replay against hand-labeled ad breaks.

labels.csv:  start,end       (seconds or mm:ss / h:mm:ss; one ad break per row)
    12:30,15:00
    28:10,31:05

Sharing a labeled clip + its score is the most useful thing a contributor
can do: it turns "works on my TV" into a regression test.
"""

from __future__ import annotations

import csv
from dataclasses import dataclass
from pathlib import Path

from .runner import FrameRecord


def parse_time(s: str) -> float:
    s = s.strip()
    parts = [float(p) for p in s.split(":")]
    t = 0.0
    for p in parts:
        t = t * 60 + p
    return t


def load_labels(path: str | Path) -> list[tuple[float, float]]:
    out = []
    with open(path, newline="", encoding="utf-8") as f:
        for row in csv.reader(f):
            if not row or row[0].strip().lower() in ("start", "") or row[0].startswith("#"):
                continue
            out.append((parse_time(row[0]), parse_time(row[1])))
    return sorted(out)


@dataclass
class Score:
    ad_seconds: float
    ad_muted_pct: float          # higher is better
    program_seconds: float
    program_muted_pct: float     # lower is better (false mutes)
    mean_mute_latency_s: float | None
    missed_breaks: int
    breaks: int

    def __str__(self) -> str:
        lat = f"{self.mean_mute_latency_s:.1f}s" if self.mean_mute_latency_s is not None else "n/a"
        return (f"Ads muted:        {self.ad_muted_pct:5.1f}% of {self.ad_seconds:.0f}s\n"
                f"Program muted:    {self.program_muted_pct:5.1f}% of {self.program_seconds:.0f}s (false mutes)\n"
                f"Mute latency:     {lat} average\n"
                f"Breaks missed:    {self.missed_breaks} of {self.breaks}")


def score(records: list[FrameRecord], labels: list[tuple[float, float]]) -> Score:
    def in_ad(t):
        return any(a <= t < b for a, b in labels)

    ad = ad_m = prog = prog_m = 0.0
    for i, r in enumerate(records):
        dt = (records[i + 1].t - r.t) if i + 1 < len(records) else 0.0
        if in_ad(r.t):
            ad += dt
            ad_m += dt if r.muted else 0
        else:
            prog += dt
            prog_m += dt if r.muted else 0
    lats, missed = [], 0
    for a, b in labels:
        first = next((r.t for r in records if a <= r.t < b and r.muted), None)
        if first is None:
            missed += 1
        else:
            lats.append(first - a)
    return Score(ad, 100 * ad_m / ad if ad else 0.0, prog, 100 * prog_m / prog if prog else 0.0,
                 sum(lats) / len(lats) if lats else None, missed, len(labels))
