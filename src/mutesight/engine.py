"""Decision engine: combine detector votes, predict breaks, apply hysteresis.

Plain Python with no dependencies so it can be ported line-for-line (C++ for
ESP32, Swift for iOS). The normative spec is docs/ARCHITECTURE.md
("Decision engine spec"); keep the two in sync.

Fast paths (switch on this frame):
  * an instant AD vote (an "Ad" badge on screen)            -> mute
  * a fade-out or black frame while a break is due          -> mute (predictive)
  * an instant PROGRAM vote (logo clearly back)             -> unmute
  * the on-screen ad countdown of the last ad reaches zero  -> unmute

Slow path (everything else): hysteresis. Muting needs `mute_after_s` of
steady AD evidence (only `predicted_mute_after_s` when a break is due);
unmuting needs `unmute_after_s`. Ties go to PROGRAM, so a confused system
fails *unmuted*.

Break model: every real break (muted >= min_break_s) is recorded. The median
program-segment length between breaks says when the next one is due.
"""

from __future__ import annotations

from collections import deque
from dataclasses import dataclass

from .types import Decision, Verdict, Vote


@dataclass
class EngineConfig:
    mute_after_s: float = 1.5
    unmute_after_s: float = 0.3
    predicted_mute_after_s: float = 0.2
    max_mute_s: float = 300.0
    cooldown_after_forced_unmute_s: float = 60.0
    decisive_confidence: float = 0.8
    # transitions
    dark_threshold: float = 18.0        # mean luma below this = black frame
    fade_drop: float = 0.35             # luma fell this fraction from its recent peak...
    fade_floor: float = 70.0            # ...and is now below this
    fade_window_s: float = 0.8
    fade_min_frames: float = 4          # or: luma fell on this many frames in a row...
    fade_min_drop: float = 0.15         # ...by at least this fraction in total (catches fades early)
    black_policy: str = "predict"       # predict | always | never
    preempt_block_confidence: float = 0.85  # logo this sure during a fade = scene fade, not a break
    countdown_lead_s: float = 0.1
    # break model
    min_break_s: float = 15.0
    min_segment_s: float = 60.0
    prior_segment_s: float = 360.0
    due_fraction: float = 0.7

    @classmethod
    def from_dict(cls, d: dict | None) -> "EngineConfig":
        d = d or {}
        out = {}
        for k, v in d.items():
            if k in cls.__dataclass_fields__:
                out[k] = str(v) if k == "black_policy" else float(v)
        return cls(**out)


def _median(xs: list[float]) -> float:
    s = sorted(xs)
    n = len(s)
    return s[n // 2] if n % 2 else (s[n // 2 - 1] + s[n // 2]) / 2


class BreakModel:
    """Learns how often breaks come and how long they last."""

    def __init__(self, cfg: EngineConfig):
        self.cfg = cfg
        self.breaks: list[tuple[float, float]] = []
        self.segments: list[float] = []
        self.session_start: float | None = None
        self.last_end: float | None = None
        self._start: float | None = None

    def expected_segment(self) -> float:
        return _median(self.segments[-8:]) if self.segments else self.cfg.prior_segment_s

    def expected_break(self) -> float | None:
        return _median([b - a for a, b in self.breaks[-8:]]) if self.breaks else None

    def due_in(self, now: float) -> float:
        if self.last_end is not None:
            ref = self.last_end
        else:
            ref = self.session_start if self.session_start is not None else now
        due_at = max(self.cfg.min_segment_s, self.cfg.due_fraction * self.expected_segment())
        return due_at - (now - ref)

    def is_due(self, now: float) -> bool:
        return self.due_in(now) <= 0

    def on_mute(self, now: float) -> None:
        self._start = now

    def on_unmute(self, now: float, forced: bool = False) -> None:
        if self._start is None:
            return
        if forced:
            self.last_end = now
        elif now - self._start >= self.cfg.min_break_s:
            if self.last_end is not None:
                self.segments.append(self._start - self.last_end)
            self.breaks.append((self._start, now))
            self.last_end = now
        # shorter than min_break_s: a false alarm, don't learn from it
        self._start = None


def filter_votes(votes: list[Vote], dark: bool) -> list[Vote]:
    """On a black frame, 'no logo' / 'no badge' mean nothing; a visible logo or badge still does."""
    if not dark:
        return list(votes)
    return [v for v in votes if v.instant or (v.verdict == Verdict.PROGRAM and v.confidence >= 0.75)]


def combine_votes(votes: list[Vote], dark: bool = False) -> Verdict:
    votes = filter_votes(votes, dark)
    ad = max((v.confidence for v in votes if v.verdict == Verdict.AD), default=0.0)
    prog = max((v.confidence for v in votes if v.verdict == Verdict.PROGRAM), default=0.0)
    if ad == 0.0 and prog == 0.0:
        return Verdict.UNKNOWN
    return Verdict.AD if ad > prog else Verdict.PROGRAM


def is_decisive(votes: list[Vote], threshold: float) -> bool:
    return any(v.verdict != Verdict.UNKNOWN and (v.instant or v.confidence >= threshold) for v in votes)


def _best(votes: list[Vote], verdict: Verdict, instant_only: bool = False) -> Vote | None:
    c = [v for v in votes if v.verdict == verdict and (v.instant or not instant_only)]
    return max(c, key=lambda v: v.confidence) if c else None


class DecisionEngine:
    def __init__(self, config: EngineConfig | None = None):
        self.cfg = config or EngineConfig()
        self.model = BreakModel(self.cfg)
        self.state = Verdict.PROGRAM
        self.state_since: float | None = None
        self._pending: Verdict | None = None
        self._pending_since = 0.0
        self._no_mute_until = float("-inf")
        self._luma: deque[tuple[float, float]] = deque()
        self._dec_count = 0
        self._dec_start = 0.0
        self._prev_luma: float | None = None
        self._preempted = False
        self._ad_end: float | None = None
        self._ad_end_final = False

    # -- helpers -------------------------------------------------------------
    def _fading(self, now: float, luma: float) -> bool:
        cfg = self.cfg
        # 1) Gradual: brightness fell on N consecutive frames (a scene *cut* is one big step, a fade is a ramp).
        if self._prev_luma is not None and luma < self._prev_luma - 0.5:
            self._dec_count += 1
        else:
            self._dec_count, self._dec_start = 0, luma
        self._prev_luma = luma
        ramp = (self._dec_count >= cfg.fade_min_frames and self._dec_start > 0
                and (self._dec_start - luma) >= cfg.fade_min_drop * self._dec_start)
        # 2) Deep: well below the recent peak and fairly dark already.
        self._luma.append((now, luma))
        while self._luma and now - self._luma[0][0] > cfg.fade_window_s:
            self._luma.popleft()
        peak = max(l for _, l in self._luma)
        deep = luma <= cfg.fade_floor and peak > 0 and (peak - luma) >= cfg.fade_drop * peak
        return ramp or deep

    def _switch(self, to: Verdict, now: float, reason: str, d: Decision, forced: bool = False) -> Decision:
        if to == Verdict.AD:
            self.model.on_mute(now)
        else:
            self.model.on_unmute(now, forced)
            self._preempted = False
            self._ad_end = None
        self.state = to
        self.state_since = now
        self._pending = None
        d.state, d.changed, d.reason = to, True, reason
        return d

    # -- main ----------------------------------------------------------------
    def update(self, votes: list[Vote], now: float, luma: float | None = None, dark: bool = False) -> Decision:
        cfg = self.cfg
        if self.state_since is None:
            self.state_since = now
            self.model.session_start = now
        fading = False
        if luma is not None:
            dark = dark or luma < cfg.dark_threshold
            fading = self._fading(now, luma)
        transition = dark or fading

        usable = filter_votes(votes, dark)
        if self.state == Verdict.AD and self._preempted and transition:
            # Mid-fade after a predictive mute: a half-visible logo isn't a reason to flap back.
            usable = [v for v in usable if v.verdict != Verdict.PROGRAM]
        evidence = combine_votes(usable)
        d = Decision(self.state, evidence, votes=list(votes), transition=transition, due_in=self.model.due_in(now))

        for v in usable:  # remember any on-screen ad countdown
            if v.verdict == Verdict.AD and v.remaining_s is not None:
                self._ad_end = (v.observed_at if v.observed_at is not None else now) + v.remaining_s
                self._ad_end_final = v.final is not False

        inst_ad = _best(usable, Verdict.AD, instant_only=True)
        inst_prog = _best(usable, Verdict.PROGRAM, instant_only=True)
        in_cooldown = now < self._no_mute_until

        if self.state == Verdict.AD:
            if now - self.state_since >= cfg.max_mute_s:
                self._no_mute_until = now + cfg.cooldown_after_forced_unmute_s
                return self._switch(Verdict.PROGRAM, now, "max_mute_s reached; forced unmute", d, forced=True)
            if inst_ad is None:
                if self._ad_end is not None and self._ad_end_final and now >= self._ad_end - cfg.countdown_lead_s:
                    return self._switch(Verdict.PROGRAM, now, "ad countdown finished", d)
                if inst_prog is not None:
                    return self._switch(Verdict.PROGRAM, now, f"{inst_prog.detector}: {inst_prog.detail}", d)
        else:
            if inst_ad is not None:  # the badge is definitive; it even overrides cooldown
                return self._switch(Verdict.AD, now, f"{inst_ad.detector}: {inst_ad.detail}", d)
            if transition and not in_cooldown and cfg.black_policy != "never":
                strong_prog = _best(usable, Verdict.PROGRAM)
                blocked = strong_prog is not None and strong_prog.confidence >= cfg.preempt_block_confidence
                if not blocked and (cfg.black_policy == "always" or self.model.is_due(now)):
                    self._preempted = True
                    kind = "black frame" if dark else "fade to black"
                    return self._switch(Verdict.AD, now, f"predicted: {kind}, break due", d)

        # Slow path: hysteresis.
        if evidence == Verdict.UNKNOWN:
            return d
        if evidence == self.state:
            self._pending = None
            return d
        if evidence == Verdict.AD and in_cooldown:
            d.reason = "cooldown after forced unmute"
            return d
        if self._pending != evidence:
            self._pending = evidence
            self._pending_since = now
        if evidence == Verdict.AD:
            needed = cfg.predicted_mute_after_s if self.model.is_due(now) else cfg.mute_after_s
        else:
            needed = cfg.unmute_after_s
        if now - self._pending_since >= needed:
            top = _best(usable, evidence)
            return self._switch(evidence, now, f"{top.detector}: {top.detail}", d)
        return d
