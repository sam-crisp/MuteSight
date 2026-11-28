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

    confidence is 0..1. Detectors that only ever find *positive* evidence
    (e.g. OCR spotting "Ad 1 of 3") should return None when they see nothing,
    rather than voting PROGRAM, because absence of ad text proves nothing.
    """

    detector: str
    verdict: Verdict
    confidence: float
    detail: str = ""


@dataclass
class Decision:
    state: Verdict                 # PROGRAM (unmuted) or AD (muted)
    evidence: Verdict              # what this frame looked like after combining votes
    changed: bool = False
    reason: str = ""
    votes: list[Vote] = field(default_factory=list)

    @property
    def muted(self) -> bool:
        return self.state == Verdict.AD
