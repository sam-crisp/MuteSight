"""Main loop shared by `run` (live) and `replay` (recorded video)."""

from __future__ import annotations

import csv
import logging
import time
from dataclasses import dataclass, field

import cv2
import numpy as np

from .controllers import TVController
from .detectors import Detector, build_detectors
from .engine import DecisionEngine, EngineConfig, is_decisive
from .screen import ScreenRectifier
from .sources import FrameSource
from .types import Decision, Verdict

log = logging.getLogger(__name__)


@dataclass
class FrameRecord:
    t: float
    evidence: Verdict
    muted: bool
    changed: bool
    reason: str
    votes: str
    proc_ms: float = 0.0


@dataclass
class RunResult:
    records: list[FrameRecord] = field(default_factory=list)
    proc_ms: list[float] = field(default_factory=list)

    @property
    def transitions(self) -> list[FrameRecord]:
        return [r for r in self.records if r.changed]

    def timing(self) -> str:
        if not self.proc_ms:
            return "no frames"
        xs = sorted(self.proc_ms)
        pct = lambda q: xs[min(len(xs) - 1, int(q * len(xs)))]  # noqa: E731
        return f"processing per frame: p50 {pct(0.5):.1f} ms, p95 {pct(0.95):.1f} ms, max {xs[-1]:.1f} ms"


class Runner:
    def __init__(self, cfg: dict, controller: TVController, detectors: list[Detector] | None = None,
                 preview: bool = False, timeline_path: str | None = None, keep_records: bool = True):
        self.cfg = cfg
        self.controller = controller
        self.detectors = detectors if detectors is not None else build_detectors(cfg)
        self.rectifier = ScreenRectifier.from_config(cfg)
        ecfg = dict(cfg.get("engine") or {})
        if "dark_threshold" in cfg:  # v0.1 configs had it at the top level
            ecfg.setdefault("dark_threshold", cfg["dark_threshold"])
        self.engine = DecisionEngine(EngineConfig.from_dict(ecfg))
        self.only_when_uncertain = cfg.get("detectors", {}).get("vision_llm", {}).get("only_when_uncertain", True)
        self.preview = preview
        self.timeline_path = timeline_path
        self.keep_records = keep_records
        self.paused = False
        if not self.detectors:
            log.warning("No detectors are active; nothing will ever be muted.")

    def step(self, screen: np.ndarray, now: float) -> Decision:
        votes = []
        for d in self.detectors:
            if d.expensive:
                continue
            v = d.analyze(screen, now)
            if v is not None:
                votes.append(v)
        if not (self.only_when_uncertain and is_decisive(votes, self.engine.cfg.decisive_confidence)):
            for d in self.detectors:
                if d.expensive:
                    v = d.analyze(screen, now)
                    if v is not None:
                        votes.append(v)
        small = cv2.resize(screen, (96, 54), interpolation=cv2.INTER_AREA)
        luma = float(cv2.cvtColor(small, cv2.COLOR_BGR2GRAY).mean())
        return self.engine.update(votes, now, luma=luma)

    def run(self, source: FrameSource) -> RunResult:
        result = RunResult()
        writer = None
        fh = None
        if self.timeline_path:
            fh = open(self.timeline_path, "w", newline="", encoding="utf-8")
            writer = csv.writer(fh)
            writer.writerow(["t", "evidence", "muted", "changed", "reason", "votes"])
        try:
            self.controller.warm_up()
        except Exception as e:
            log.warning("Controller warm-up failed (will retry on first mute): %s", e)
        try:
            for now, frame in source.frames():
                t0 = time.perf_counter()
                screen = self.rectifier.warp(frame)
                decision = self.step(screen, now)
                cmd_ms = 0.0
                if decision.changed and not self.paused:
                    t1 = time.perf_counter()
                    try:
                        self.controller.set_muted(decision.muted)
                    except Exception as e:
                        log.error("Controller error: %s", e)
                    cmd_ms = (time.perf_counter() - t1) * 1000
                proc_ms = (time.perf_counter() - t0) * 1000 - cmd_ms
                if decision.changed:
                    log.info("%8.2fs  %s  (%s)  [detect %.1f ms, command %.1f ms]", now,
                             "MUTE  " if decision.muted else "UNMUTE", decision.reason, proc_ms, cmd_ms)
                result.proc_ms.append(proc_ms)
                rec = FrameRecord(now, decision.evidence, decision.muted, decision.changed, decision.reason,
                                  "; ".join(f"{v.detector}={v.verdict.value}:{v.confidence:.2f} {v.detail}"
                                            for v in decision.votes), proc_ms)
                if self.keep_records:
                    result.records.append(rec)
                if writer:
                    writer.writerow([f"{rec.t:.3f}", rec.evidence.value, int(rec.muted), int(rec.changed),
                                     rec.reason, rec.votes])
                if self.preview and not self._show(screen, decision):
                    break
        except KeyboardInterrupt:
            log.info("Stopping")
        finally:
            if fh:
                fh.close()
            if self.engine.state == Verdict.AD and not self.paused:
                try:
                    self.controller.set_muted(False)  # never leave the TV muted on exit
                except Exception:
                    pass
            for d in self.detectors:
                d.close()
            self.controller.close()
            if self.preview:
                cv2.destroyAllWindows()
        return result

    def _show(self, screen: np.ndarray, decision: Decision) -> bool:
        img = screen.copy()
        for det in self.detectors:
            for r in getattr(det, "regions", []):
                x, y, w, h = r.rect
                cv2.rectangle(img, (x, y), (x + w, y + h), (0, 255, 255), 1)
        label = "PAUSED" if self.paused else ("MUTED (ad)" if decision.muted else "LIVE (program)")
        color = (128, 128, 128) if self.paused else ((0, 0, 255) if decision.muted else (0, 200, 0))
        cv2.rectangle(img, (0, 0), (img.shape[1], 34), (0, 0, 0), -1)
        due = "break DUE" if (decision.due_in or 0) <= 0 else f"break due in {decision.due_in:.0f}s"
        cv2.putText(img, f"{label}   frame: {decision.evidence.value}   {due}", (10, 24),
                    cv2.FONT_HERSHEY_SIMPLEX, 0.6, color, 2)
        for i, v in enumerate(decision.votes[:4]):
            cv2.putText(img, f"{v.detector}: {v.verdict.value} {v.confidence:.2f} {v.detail}"[:90],
                        (10, img.shape[0] - 12 - 20 * i), cv2.FONT_HERSHEY_SIMPLEX, 0.5, (255, 255, 255), 1)
        cv2.imshow("MuteSight  (q = quit, p = pause)", img)
        key = cv2.waitKey(1) & 0xFF
        if key == ord("q"):
            return False
        if key == ord("p"):
            self.paused = not self.paused
            if self.paused:
                self.controller.set_muted(False)
            log.info("Automation %s", "paused" if self.paused else "resumed")
        return True
