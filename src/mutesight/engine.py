"""Decision engine: combine detector votes and apply hysteresis.

This is the heart of the project and is intentionally plain Python with no
dependencies so it can be ported line-for-line to other platforms. See
docs/ARCHITECTURE.md ("Decision engine spec").

Rules:
  1. Dark frames (TV off, fade-to-black between segments) count as UNKNOWN.
  2. Per frame, the strongest AD vote is compared with the strongest PROGRAM
     vote. Ties go to PROGRAM, so a confused system fails *unmuted*.
  3. UNKNOWN frames are ignored: they neither advance nor reset a pending switch.
  4. Muting needs `mute_after_s` of continuous AD evidence; unmuting needs only
     `unmute_after_s` of PROGRAM evidence. Missing a play is worse than
     hearing the first second of an ad.
  5. Safety valve: if muted longer than `max_mute_s`, force unmute and refuse
     to re-mute for `cooldown_after_forced_unmute_s` (likely a calibration
     problem, e.g. you changed channels and the logo template no longer matches).
"""

from __future__ import annotations

from dataclasses import dataclass

from .types import Decision, Verdict, Vote


@dataclass
class EngineConfig:
    mute_after_s: float = 1.5
    unmute_after_s: float = 0.5
    max_mute_s: float = 300.0
    cooldown_after_forced_unmute_s: float = 60.0
    decisive_confidence: float = 0.8

    @classmethod
    def from_dict(cls, d: dict | None) -> "EngineConfig":
        d = d or {}
        fields = cls.__dataclass_fields__
        return cls(**{k: float(v) for k, v in d.items() if k in fields})


def combine_votes(votes: list[Vote], dark: bool = False) -> Verdict:
    if dark:
        return Verdict.UNKNOWN
    ad = max((v.confidence for v in votes if v.verdict == Verdict.AD), default=0.0)
    prog = max((v.confidence for v in votes if v.verdict == Verdict.PROGRAM), default=0.0)
    if ad == 0.0 and prog == 0.0:
        return Verdict.UNKNOWN
    return Verdict.AD if ad > prog else Verdict.PROGRAM


def is_decisive(votes: list[Vote], threshold: float) -> bool:
    return any(v.verdict != Verdict.UNKNOWN and v.confidence >= threshold for v in votes)


class DecisionEngine:
    def __init__(self, config: EngineConfig | None = None):
        self.cfg = config or EngineConfig()
        self.state = Verdict.PROGRAM
        self.state_since: float | None = None
        self._pending: Verdict | None = None
        self._pending_since = 0.0
        self._no_mute_until = float("-inf")

    def reset(self, now: float) -> None:
        self.state = Verdict.PROGRAM
        self.state_since = now
        self._pending = None

    def _switch(self, to: Verdict, now: float, reason: str, evidence: Verdict, votes: list[Vote]) -> Decision:
        self.state = to
        self.state_since = now
        self._pending = None
        return Decision(self.state, evidence, changed=True, reason=reason, votes=votes)

    def update(self, votes: list[Vote], now: float, dark: bool = False) -> Decision:
        if self.state_since is None:
            self.state_since = now
        evidence = combine_votes(votes, dark)

        # Safety valve.
        if self.state == Verdict.AD and now - self.state_since >= self.cfg.max_mute_s:
            self._no_mute_until = now + self.cfg.cooldown_after_forced_unmute_s
            return self._switch(Verdict.PROGRAM, now, "max_mute_s reached; forced unmute", evidence, votes)

        if evidence == Verdict.UNKNOWN:
            return Decision(self.state, evidence, votes=votes)

        if evidence == self.state:
            self._pending = None
            return Decision(self.state, evidence, votes=votes)

        if evidence == Verdict.AD and now < self._no_mute_until:
            return Decision(self.state, evidence, reason="cooldown after forced unmute", votes=votes)

        if self._pending != evidence:
            self._pending = evidence
            self._pending_since = now

        needed = self.cfg.mute_after_s if evidence == Verdict.AD else self.cfg.unmute_after_s
        if now - self._pending_since >= needed:
            top = max((v for v in votes if v.verdict == evidence), key=lambda v: v.confidence)
            return self._switch(evidence, now, f"{top.detector}: {top.detail}".strip(": "), evidence, votes)
        return Decision(self.state, evidence, votes=votes)
