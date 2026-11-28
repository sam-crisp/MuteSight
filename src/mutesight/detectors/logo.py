"""Logo / score-bug presence detector. The workhorse.

Networks keep a logo ("bug") in a corner during programs and drop it during
commercials. Sports broadcasts do the same with the score bug. During
calibration you crop one or more of these from the screen; at runtime we
look for them in a slightly padded window around where they were.

  any template found  -> PROGRAM
  none found          -> AD

"edges" mode (default) matches Canny edge maps instead of raw pixels, which
copes with semi-transparent logos and with the picture behind them changing.
"""

from __future__ import annotations

import logging
from dataclasses import dataclass

import cv2
import numpy as np

from ..types import Verdict, Vote
from .base import Detector

log = logging.getLogger(__name__)


def preprocess(img: np.ndarray, mode: str) -> np.ndarray:
    gray = img if img.ndim == 2 else cv2.cvtColor(img, cv2.COLOR_BGR2GRAY)
    if mode == "gray":
        return cv2.GaussianBlur(gray, (3, 3), 0)
    blur = cv2.GaussianBlur(gray, (3, 3), 0)
    edges = cv2.Canny(blur, 50, 150)
    # Thicken edges slightly so 1-2px camera jitter doesn't kill the match.
    return cv2.dilate(edges, np.ones((3, 3), np.uint8))


def texture_score(img: np.ndarray) -> float:
    """Low values mean a flat template that can't be matched reliably."""
    gray = img if img.ndim == 2 else cv2.cvtColor(img, cv2.COLOR_BGR2GRAY)
    return float(cv2.Laplacian(gray, cv2.CV_64F).var())


@dataclass
class Region:
    name: str
    rect: tuple[int, int, int, int]  # x, y, w, h in rectified screen pixels
    template: np.ndarray               # preprocessed
    pad: int = 12
    threshold: float | None = None


class LogoDetector(Detector):
    name = "logo"

    def __init__(self, regions: list[Region], threshold: float = 0.55, mode: str = "edges"):
        self.regions = regions
        self.threshold = threshold
        self.mode = mode

    @classmethod
    def from_config(cls, dcfg: dict, resolve) -> "LogoDetector | None":
        mode = dcfg.get("mode", "edges")
        regions = []
        for r in dcfg.get("regions", []) or []:
            path = resolve(r["template"])
            tpl = cv2.imread(str(path), cv2.IMREAD_GRAYSCALE)
            if tpl is None:
                log.error("Template not found or unreadable: %s", path)
                continue
            regions.append(Region(
                name=r.get("name", path.stem),
                rect=tuple(int(v) for v in r["rect"]),
                template=preprocess(tpl, mode),
                pad=int(r.get("pad", 12)),
                threshold=r.get("threshold"),
            ))
        if not regions:
            log.warning("Logo detector enabled but has no regions; run `mutesight calibrate`.")
            return None
        return cls(regions, float(dcfg.get("threshold", 0.55)), mode)

    def score_region(self, screen: np.ndarray, region: Region) -> float:
        x, y, w, h = region.rect
        H, W = screen.shape[:2]
        p = region.pad
        x0, y0 = max(0, x - p), max(0, y - p)
        x1, y1 = min(W, x + w + p), min(H, y + h + p)
        window = preprocess(screen[y0:y1, x0:x1], self.mode)
        th, tw = region.template.shape[:2]
        if window.shape[0] < th or window.shape[1] < tw:
            return 0.0
        if not window.any():  # blank window: definitely no logo
            return 0.0
        res = cv2.matchTemplate(window, region.template, cv2.TM_CCOEFF_NORMED)
        return float(np.nan_to_num(res).max())

    def analyze(self, screen: np.ndarray, now: float) -> Vote:
        best_name, best = self.regions[0].name, -1.0
        for region in self.regions:
            s = self.score_region(screen, region)
            thr = region.threshold if region.threshold is not None else self.threshold
            if s >= thr:
                # Map score above threshold to confidence 0.75..1.0
                conf = 0.75 + 0.25 * min(1.0, (s - thr) / max(1e-6, 1.0 - thr))
                return Vote(self.name, Verdict.PROGRAM, conf, f"{region.name} present ({s:.2f})")
            if s > best:
                best_name, best = region.name, s
        # Nothing matched. Far below threshold is stronger evidence than near-miss.
        best = max(best, 0.0)
        conf = 0.6 + 0.3 * min(1.0, (self.threshold - best) / max(1e-6, self.threshold))
        return Vote(self.name, Verdict.AD, conf, f"no logo (best {best_name} {best:.2f})")
