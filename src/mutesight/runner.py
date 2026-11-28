"""Main loop shared by `run` (live) and `replay` (recorded video)."""

from __future__ import annotations

import csv
import logging
from dataclasses import dataclass, field

import cv2
import numpy as np

from .controllers import TVController
from .detectors import Detector, build_detectors
from .engine import DecisionEngine, EngineConfig, is_decisive
from .screen import ScreenRectifier, is_dark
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


@dataclass
class RunResult:
    records: list[FrameRecord] = field(default_factory=list)

    @property
    def transitions(self) -> list[FrameRecord]:
        return [r for r in self.records if r.changed]


class Runner:
    def __init__(self, cfg: dict, controller: TVController, detectors: list[Detector] | None = None,
                 preview: bool = False, timeline_path: str | None = None, keep_records: bool = True):
        self.cfg = cfg
        self.controller = controller
        self.detectors = detectors if detectors is not None else build_detectors(cfg)
        self.rectifier = ScreenRectifier.from_config(cfg)
        self.engine = DecisionEngine(EngineConfig.from_dict(cfg.get("engine")))
        self.dark_threshold = float(cfg.get("dark_threshold", 18))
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
        return self.engine.update(votes, now, dark=is_dark(screen, self.dark_threshold))

    def run(self, source: FrameSource) -> RunResult:
        result = RunResult()
        writer = None
        fh = None
        if self.timeline_path:
            fh = open(self.timeline_path, "w", newline="", encoding="utf-8")
            writer = csv.writer(fh)
            writer.writerow(["t", "evidence", "muted", "changed", "reason", "votes"])
        try:
            for now, frame in source.frames():
                screen = self.rectifier.warp(frame)
                decision = self.step(screen, now)
                if decision.changed and not self.paused:
                    log.info("%8.1fs  %s  (%s)", now, "MUTE  " if decision.muted else "UNMUTE", decision.reason)
                    try:
                        self.controller.set_muted(decision.muted)
                    except Exception as e:
                        log.error("Controller error: %s", e)
                rec = FrameRecord(now, decision.evidence, decision.muted, decision.changed, decision.reason,
                                  "; ".join(f"{v.detector}={v.verdict.value}:{v.confidence:.2f} {v.detail}"
                                            for v in decision.votes))
                if self.keep_records:
                    result.records.append(rec)
                if writer:
                    writer.writerow([f"{rec.t:.2f}", rec.evidence.value, int(rec.muted), int(rec.changed),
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
        cv2.putText(img, f"{label}   frame: {decision.evidence.value}", (10, 24),
                    cv2.FONT_HERSHEY_SIMPLEX, 0.7, color, 2)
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
