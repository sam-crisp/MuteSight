"""Shared types. Kept dependency-free so the decision logic is easy to port (C++/Swift)."""

from __future__ import annotations

from dataclasses import dataclass, field
from enum import Enum


class Verdict(str, Enum):
    PROGRAM = "program"
    AD = "ad"
    UNKNOWN = "unknown"


@dataclass(frozen=True)
class Vote:
    """One detector's opinion about one frame.

    confidence  0..1.
    instant     definitive evidence (an "Ad" badge on screen, the network logo
                clearly back): the engine switches on this frame, no waiting.
    remaining_s an on-screen ad countdown ("Ad · 0:15"), measured at observed_at.
    final       True if this is the last ad in the break ("Ad 2 of 2"), False if
                more follow, None if unknown.

    Detectors that only find *positive* evidence (OCR spotting ad text) return
    None when they see nothing: absence of ad text proves nothing.
    """

    detector: str
    verdict: Verdict
    confidence: float
    detail: str = ""
    instant: bool = False
    remaining_s: float | None = None
    final: bool | None = None
    observed_at: float | None = None


@dataclass
class Decision:
    state: Verdict                 # PROGRAM (unmuted) or AD (muted)
    evidence: Verdict              # what this frame looked like after combining votes
    changed: bool = False
    reason: str = ""
    votes: list[Vote] = field(default_factory=list)
    transition: bool = False       # dark frame or fade-out in progress
    due_in: float | None = None    # seconds until the next break is "due" (<=0: due now)

    @property
    def muted(self) -> bool:
        return self.state == Verdict.AD
