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
    mute_latency_ms: list[float]     # per break; negative = muted before the labeled start (predicted)
    unmute_latency_ms: list[float]   # per break, after the labeled end
    missed_breaks: int
    breaks: int

    @property
    def mean_mute_latency_s(self) -> float | None:
        return sum(self.mute_latency_ms) / len(self.mute_latency_ms) / 1000 if self.mute_latency_ms else None

    def __str__(self) -> str:
        fmt = lambda xs: ", ".join(f"{x:+.0f}" for x in xs) or "n/a"  # noqa: E731
        return (f"Ads muted:        {self.ad_muted_pct:5.1f}% of {self.ad_seconds:.0f}s\n"
                f"Program muted:    {self.program_muted_pct:5.1f}% of {self.program_seconds:.0f}s (false mutes)\n"
                f"Mute latency:     {fmt(self.mute_latency_ms)} ms per break\n"
                f"Unmute latency:   {fmt(self.unmute_latency_ms)} ms per break\n"
                f"Breaks missed:    {self.missed_breaks} of {self.breaks}")


def score(records: list[FrameRecord], labels: list[tuple[float, float]], lookback_s: float = 5.0) -> Score:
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
    mute_lat, unmute_lat, missed = [], [], 0
    for a, b in labels:
        # the mute transition that belongs to this break (may come slightly early if predicted)
        start = next((r.t for r in records if r.changed and r.muted and a - lookback_s <= r.t < b), None)
        if start is None and any(r.muted for r in records if a <= r.t < b):
            start = a  # already muted going in
        if start is None:
            missed += 1
            continue
        mute_lat.append((start - a) * 1000)
        end = next((r.t for r in records if r.t > start and r.changed and not r.muted), None)
        if end is not None:
            unmute_lat.append((end - b) * 1000)
    return Score(ad, 100 * ad_m / ad if ad else 0.0, prog, 100 * prog_m / prog if prog else 0.0,
                 mute_lat, unmute_lat, missed, len(labels))
